(** The capability checker: what a module declares it [needs], and whether the
    code inside it stays within that grant.

    [cap_annots_in_expr], [check_module_needs] (1,296 lines — the
    second-largest function in the checker), [cap_in_solved_ty],
    [check_json_cap_sites], [check_mint_cap_sites]
    and the four [fn_*_capability_closures] accessors.  Lifted verbatim out of
    [Typecheck] on 2026-08-26; the largest single win in Phase 6.

    Its only contact with the inference knot is a single call to [repr] —
    which is why a band this big can leave a file whose inference is
    thoroughly mutually recursive.

    The [free_vars_*] walkers it uses live in [Typecheck_types] rather than
    here: [warn_unused_params] sits between them and this band and calls them,
    so they could not travel down with it.  See the commit that moved them.

    See specs/plans/2026-08-19-compiler-file-decomposition.md (Phase 6,
    Task 6.6). *)

open Typecheck_types
open Typecheck_env
open Typecheck_builtins

(** Validate the scopes of a `needs` list (a module's [DNeeds] or a
    function's [fn_needs]): each scope must suit its capability, and a path
    scope must be absolute.  [sp] is the clause's span, the fallback when an
    entry has no name span. *)
let validate_cap_scopes (errors : Err.ctx) ~(sp : Ast.span)
    (caps : (Ast.name list * string option) list) : unit =
  let scoped = List.map (fun (names, scope) ->
      (String.concat "." (List.map (fun (n : Ast.name) -> n.txt) names), scope)
    ) caps in
  (* A path scope is only meaningful on a filesystem capability, and only
     when absolute.  Both are errors rather than warnings: the scope would
     otherwise be kept and silently ignored (non-filesystem) or mean a
     different directory per working directory (relative), and either reads
     as enforcement that is not there.  Reported at the capability name. *)
  List.iter2 (fun (names, _) (cap, scope) ->
      match scope with
      | None -> ()
      | Some path ->
        let span = match List.rev names with
          | (n : Ast.name) :: _ -> n.span
          | [] -> sp
        in
        let is_net_cap = March_caps.Cap_lattice.cap_subsumes "IO.Network" cap in
        if not (March_caps.Cap_scope.is_scopable cap) then
          Err.error ~code:Err.Code.invalid_cap_scope errors ~span
            (if is_net_cap then
               Printf.sprintf
                 "`%s` does not take a path scope or a host scope; only \
                  `IO.NetConnect` takes a host, so `(\"%s\")` would be \
                  ignored.\n\
                  hint: scope the outbound capability instead, e.g. \
                  `needs IO.NetConnect(\"%s\")`; it also bounds the TLS \
                  connections built on it."
                 cap path path
             else
               Printf.sprintf
                 "`%s` does not take a path scope; only filesystem \
                  capabilities do (`IO.FileRead`, `IO.FileWrite`, \
                  `IO.FileSystem`), so `(\"%s\")` would be ignored.\n\
                  hint: remove the scope, or scope the filesystem capability \
                  you mean, e.g. `needs IO.FileSystem(\"%s\")`."
                 cap path path)
        else if March_caps.Cap_scope.is_host_scopable cap then
          (match March_caps.Host_scope.parse_decl (Some path) with
           | Ok _ -> ()
           | Error reason ->
             Err.error ~code:Err.Code.invalid_cap_scope errors ~span
               (Printf.sprintf
                  "The host scope `%s` on `%s` is not valid: %s.\n\
                   hint: write a host, a host and port, or `*.domain`, \
                   optionally followed by a path prefix, e.g. \
                   `needs IO.NetConnect(\"api.example.com/v1/\")`."
                  path cap reason))
        else if March_caps.Cap_scope.is_name_scopable cap then
          (match March_caps.Name_scope.parse path with
           | Ok _ -> ()
           | Error reason ->
             Err.error ~code:Err.Code.invalid_cap_scope errors ~span
               (Printf.sprintf
                  "The name scope on `%s` is not valid: %s.\n\
                   hint: give names as strings and prefixes as \
                   `prefix(\"...\")`, e.g. \
                   `needs %s(\"sessions\", prefix(\"cache.\"))`."
                  cap reason cap))
        else if snd (March_caps.Host_scope.split_options path) <> []
        then
          Err.error ~code:Err.Code.invalid_cap_scope errors ~span
            (Printf.sprintf
               "`%s` takes no options; `no_redirects` and `methods(...)` \
                apply only to `IO.NetConnect`."
               cap)
        else if not (March_caps.Cap_scope.is_absolute path) then
          Err.error ~code:Err.Code.invalid_cap_scope errors ~span
            (Printf.sprintf
               "The scope `%s` on `%s` is a relative path, so it would \
                name a different directory depending on the working \
                directory at run time.\n\
                hint: give an absolute path, one starting with `/`."
               path cap))
    caps scoped

(** The `init` arguments of an actor's supervise-block children
    (`Child f(e1, e2)`, D24): expressions that run in the actor's own spawn
    glue, so they are scanned and charged exactly like its init expression. *)
let child_init_args (actor : Ast.actor_def) : Ast.expr list =
  match actor.Ast.actor_supervise with
  | None -> []
  | Some sc -> List.concat_map (fun (sf : Ast.supervise_field) -> sf.Ast.sf_init_args) sc.Ast.sc_fields

(** [cap_annots_in_expr acc e] collects every capability named by a type
    ANNOTATION inside an expression: a [let] binding's [bind_ty], a lambda or
    local-function parameter type, a local function's return type, and
    [EAnnot].

    Check 1 historically read function SIGNATURES only, so a capability named
    inside a body escaped [needs] entirely.  That is reachable: [root_cap] is
    ambient, so a module declaring only [IO.Console] could narrow the root to
    [Cap(IO.FileWrite)] and bind it without ever putting a capability in a
    signature.  See [specs/lang/types/reject/t151_cap_let_annotation_undeclared.march].

    On [EAnnot]: the parser never produces one — desugar synthesizes the only
    instance, a hardcoded [SupervisorSpec] on an [app] block's spec field — so
    no source program can route a capability through it and there is no
    reject-witness for it in the corpus.  It is walked anyway because it costs
    one line and because the next construct desugared into an [EAnnot] should
    inherit the coverage rather than quietly reopen the gap.

    Exhaustive over [Ast.expr] with no wildcard arm, mirroring
    [March_ast.Calls.calls_in_expr]; a new expression form must break this
    build. *)
let rec cap_annots_in_expr (acc : (string * Ast.span) list) (e : Ast.expr)
  : (string * Ast.span) list =
  let of_ty acc (sp : Ast.span) (t : Ast.ty) =
    List.fold_left (fun a cap -> (cap, sp) :: a) acc (cap_paths_in_surface_ty t)
  in
  let of_ty_opt acc sp = function None -> acc | Some t -> of_ty acc sp t in
  let of_params acc sp ps =
    List.fold_left (fun a (p : Ast.param) -> of_ty_opt a sp p.param_ty) acc ps
  in
  match e with
  | Ast.ELet (b, sp) ->
    let acc = of_ty_opt acc sp b.Ast.bind_ty in
    cap_annots_in_expr acc b.Ast.bind_expr
  | Ast.EAnnot (ex, t, sp) -> cap_annots_in_expr (of_ty acc sp t) ex
  | Ast.ELam (ps, body, sp) -> cap_annots_in_expr (of_params acc sp ps) body
  | Ast.ELetFn (_, ps, ret, body, sp) ->
    let acc = of_ty_opt (of_params acc sp ps) sp ret in
    cap_annots_in_expr acc body
  | Ast.ELetQ (_, rhs, body, _) | Ast.ELetStar (_, rhs, body, _) ->
    cap_annots_in_expr (cap_annots_in_expr acc rhs) body
  | Ast.EApp (f, args, _) ->
    List.fold_left cap_annots_in_expr (cap_annots_in_expr acc f) args
  | Ast.ECon (_, args, _) -> List.fold_left cap_annots_in_expr acc args
  | Ast.EBlock (es, _) -> List.fold_left cap_annots_in_expr acc es
  | Ast.EMatch (scrut, arms, _) ->
    let acc = cap_annots_in_expr acc scrut in
    List.fold_left (fun a arm ->
        let a = Option.fold ~none:a ~some:(cap_annots_in_expr a) arm.Ast.branch_guard in
        cap_annots_in_expr a arm.Ast.branch_body) acc arms
  | Ast.ETuple (es, _) -> List.fold_left cap_annots_in_expr acc es
  | Ast.ERecord (fields, _) ->
    List.fold_left (fun a (_, ex) -> cap_annots_in_expr a ex) acc fields
  | Ast.ERecordUpdate (base, fields, _) ->
    let acc = cap_annots_in_expr acc base in
    List.fold_left (fun a (_, ex) -> cap_annots_in_expr a ex) acc fields
  | Ast.EField (inner, _, _) -> cap_annots_in_expr acc inner
  | Ast.ERestrict (es, b, _) ->
    List.fold_left cap_annots_in_expr acc (es @ [ b ])
  | Ast.EMock (es, h, b, _) ->
    List.fold_left cap_annots_in_expr acc (es @ [ h; b ])
  | Ast.EIf (cond, then_, else_, _) ->
    cap_annots_in_expr (cap_annots_in_expr (cap_annots_in_expr acc cond) then_) else_
  | Ast.ECond (arms, _) ->
    List.fold_left (fun a (ce, be) ->
        cap_annots_in_expr (cap_annots_in_expr a ce) be) acc arms
  | Ast.EPipe (a, b, _) -> cap_annots_in_expr (cap_annots_in_expr acc a) b
  | Ast.EAtom (_, args, _) -> List.fold_left cap_annots_in_expr acc args
  | Ast.ESend (a, b, _) -> cap_annots_in_expr (cap_annots_in_expr acc a) b
  | Ast.ESpawn (ex, _) -> cap_annots_in_expr acc ex
  | Ast.EDbg (Some inner, _) -> cap_annots_in_expr acc inner
  | Ast.EAssert (ex, _) -> cap_annots_in_expr acc ex
  | Ast.ESigil (_, content, _) -> cap_annots_in_expr acc content
  | Ast.ERefineMsg (content, _, _) -> cap_annots_in_expr acc content
  | Ast.EProof (p, _) -> List.fold_left cap_annots_in_expr acc (Ast.proof_children p)
  | Ast.EDbg (None, _) -> acc
  | Ast.EHole _ -> acc
  | Ast.EResultRef _ -> acc
  | Ast.ELit _ | Ast.EVar _ -> acc   (* carry no type annotation *)

(** True if [fn_name] is a hot-reload migration function: the
    "_migrate_state" suffix (Phase5C-C.5), or "_migrate_msg" and its
    generated "_migrate_msg__hcr" wrapper (DD step 6), regardless of which
    actor it belongs to. This is a local copy of
    [March_tir.Tir_names.is_migrate_fn_name]: [march_typecheck] cannot depend
    on [march_tir] ([march_tir]'s dune already depends on
    [march_typecheck]), so the bare-suffix predicate this module's
    migrate_state IO-free check needs (see below) is duplicated here rather
    than shared. Keep byte-identical to [Tir_names.is_migrate_fn_name] if
    either changes. *)
let is_migrate_fn_name (fn_name : string) : bool =
  let has sfx =
    let nl = String.length fn_name and sl = String.length sfx in
    nl >= sl && String.sub fn_name (nl - sl) sl = sfx in
  (* "_migrate_state", and the message-migration pair (DD step 6):
     "_migrate_msg" and its generated "_migrate_msg__hcr" wrapper. *)
  has "_migrate_state" || has "_migrate_msg" || has "_migrate_msg__hcr"
  || has "_migrate_state__check"

(** [fn_transitive_capability_closures_tbl env] is each function's capability set
    including everything it reaches through the reference graph:

      caps(f) = own(f) ∪ ⋃ { caps(g) | g ∈ refs(f) }

    computed to fixpoint. Sets only grow and the capability lattice is finite,
    so this terminates; mutual recursion is handled by ITERATING rather than by
    descending, so no cycle detection is needed.

    Built on [own_cap_closures] and NOT [cap_closures], deliberately: the
    latter folds in [module_wide_caps], which itself contains
    module-granularly-propagated import caps, so deriving this from it would be
    circular — and would reintroduce exactly the over-approximation this exists
    to remove (importing [List] to call [map] would inherit [pmap]'s
    [IO.Spawn]).

    Edges come from [free_vars_expr] (see [env.fn_refs]), never from a
    calls-only walk. A reference that does not resolve to a known function — a
    local binding, a parameter, a constructor, an unloaded module's member —
    contributes nothing: it has no entry, so the lookup yields [].

    This table IS load-bearing for enforcement as of 2026-08-06 —
    [check_module_needs]'s Check 4 consults it (see [import_required_caps]).

    [record_fn_caps] covers every declaration form that can hold an expression:
    [DFn] signatures/bodies/guards, default-argument expressions, actor
    handlers, [DExtern]s, module-level [DLet] bodies, [DInterface] default
    method bodies and [DImpl] method bodies. The last four were added
    2026-08-06 (see
    [specs/progress/2026-08-06-record-fn-caps-misses-dlet-and-methods.md]);
    until then they had no entry, so an edge pointing at one contributed
    nothing and the closure of anything that REACHED one was silently
    truncated — dropping a capability the pre-demand-driven Check 4 required.
    Keep this list in step with the walks in [check_module_needs]: a form with
    no entry is a fail-open hole, not merely a missing analysis.

    Returns the raw table so an in-pass consumer ([check_module_needs]'s
    demand-driven import propagation) gets O(1) lookups;
    [fn_transitive_capability_closures] is the sorted-assoc-list public view.

    Defined ABOVE [check_module_needs] because that function consumes it —
    Check 4 asks what the functions an importer actually references require,
    rather than what the imported module as a whole requires. *)
let fn_capability_rows_tbl ?(with_rows = true) (env : env)
  : (string, March_caps.Cap_rows.row) Hashtbl.t =
  (* Seeds are derived HERE, not at recording time, and only when the caller
     will actually read [deps]/[unknown] — see [record_fn_refs]. *)
  let seeds : (string, March_caps.Cap_rows.seed) Hashtbl.t =
    if not with_rows then Hashtbl.create 1
    else begin
      let t = Hashtbl.create 64 in
      Hashtbl.iter
        (fun k bodies ->
           Hashtbl.replace t k (March_caps.Cap_rows.seed_of_bodies bodies))
        env.fn_row_bodies;
      t
    end
  in
  March_caps.Cap_rows.solve ~with_rows ~scopes:env.fn_scopes ~mods:env.module_scopes ~own_caps:env.own_cap_closures
    ~refs:env.fn_refs ~seeds ()

let fn_transitive_capability_closures_tbl (env : env)
  : (string, string list) Hashtbl.t =
  (* The caps PROJECTION of the row table, not a second fixpoint.  R1 stage C
     moved this computation into [Cap_rows.solve] verbatim — same resolver,
     same [sort_uniq]-before-[normalize] ordering, same iterate-to-fixpoint
     over [fn_refs] — precisely so the flat closure and the rows cannot drift
     apart.  Two independently-maintained capability tables is this
     codebase's established failure mode; a projection cannot exhibit it. *)
  let tbl : (string, string list) Hashtbl.t = Hashtbl.create 64 in
  Hashtbl.iter
    (fun k (r : March_caps.Cap_rows.row) -> Hashtbl.replace tbl k r.caps)
    (fn_capability_rows_tbl ~with_rows:false env);
  tbl

(* ── A7: the transitive closure, answered on demand ────────────────────────
   [check_module_needs] needs a few functions' transitive capability
   closures: the names a module uses from each capability-bearing import
   (Check 4) and, sometimes, its own declared functions.  It used to get them
   from [fn_transitive_capability_closures_tbl], which solves [Cap_rows] over
   the WHOLE program, and it did that once per module with such an import (E1:
   about 80% of a typecheck on a 116-module app).  A memo of that table does
   not help: pass 2 checks modules one at a time and records each module's
   functions into the tables before the next module asks, so every request
   sees new tables (counted: 13 of 13 on the stdlib's check, 12 of 12 on a
   compile).

   So a [closure_view] answers each name from the part of the reference graph
   that name reaches, and nothing else.  The answer is the full solve's, entry
   for entry:

   - The fixpoint's value for a key in [fn_refs] is
       normalize (sort_uniq (the own caps of every key it reaches, itself
       included)),
     because [Cap_lattice.cap_subsumes] is ancestor-or-equal in a tree, so
     taking the maximal caps of a union does not depend on the order or the
     grouping of the unions.  A Tarjan walk computes it once per strongly
     connected component.
   - The solve stores that value only when it differs, as a sorted set, from
     the key's own caps; otherwise the key keeps its own caps list as
     recorded.  A key with own caps and no [fn_refs] entry keeps its own caps.
     A key with refs and no own caps ("refs-only") is present only if its
     value is non-empty.  [closure_find] reproduces all three.
   - The solve resolves a reference against the keys of the table it is
     filling, and a refs-only key joins that table partway through, when its
     value first turns non-empty.  The view resolves against every key, own
     and refs-only.  The two agree unless a reference resolves to a refs-only
     key K here AND would resolve to some other key without K: then the
     solve's answer depends on when K joined.  The view checks that on every
     edge it walks; on a hit it falls back to the full solve for the rest of
     the view ([cv_full]).

   A view is a SNAPSHOT: it copies the four tables when [check_module_needs]
   first needs a closure, which is when the old [lazy] solve ran, and later
   lookups in the same call read that snapshot even after the call has
   recorded more functions, as the old table did.  The copies are the cost of
   a view (no resolution, no fixpoint).

   [closure_view_of] reuses the last view while the tables are the same
   physical tables and no write has gone through [cap_tbl_replace] /
   [cap_tbl_remove] since ([cap_solve_generation]).  That is rare in a pass-2
   run but free.

   [MARCH_CAP_MEMO_VERIFY=1] also runs the full solve for every view and
   fails on the first lookup that differs from it.  [MARCH_CAP_SOLVE_STATS=1]
   prints at exit how many views were built, how many lookups they answered,
   and how many fell back to the full solve. *)
type closure_view = {
  cv_scopes : (string, string) Hashtbl.t;
  cv_mods : (string, string list * (string * string) list) Hashtbl.t;
  cv_own : (string, string list) Hashtbl.t;
  cv_refs : (string, string list) Hashtbl.t;
  cv_known : (string, unit) Hashtbl.t;
    (* every key of [cv_own] and [cv_refs]: what a reference resolves against *)
  cv_value : (string, string list) Hashtbl.t;
    (* Tarjan's result: each walked key's fixpoint value, as a set *)
  mutable cv_full : (string, string list) Hashtbl.t option;
    (* the full solve, once a walk has needed it *)
  mutable cv_check : (string, string list) Hashtbl.t option;
    (* the full solve [MARCH_CAP_MEMO_VERIFY] compares against *)
}

exception Closure_order_dependent

let closure_views = ref 0
let closure_lookups = ref 0
let closure_fallbacks = ref 0

let env_flag name =
  match Sys.getenv_opt name with Some ("" | "0") | None -> false | Some _ -> true

let closure_verify = lazy (env_flag "MARCH_CAP_MEMO_VERIFY")

let closure_stats_registered = ref false

let register_closure_stats () =
  if not !closure_stats_registered then begin
    closure_stats_registered := true;
    if env_flag "MARCH_CAP_SOLVE_STATS" then
      at_exit (fun () ->
          Printf.eprintf
            "march: capability closure: %d views, %d lookups, %d full solves\n%!"
            !closure_views !closure_lookups !closure_fallbacks)
  end

(* The full solve over [v]'s snapshot: [fn_transitive_capability_closures_tbl]
   without the env around it. *)
let solve_view (v : closure_view) : (string, string list) Hashtbl.t =
  let tbl = Hashtbl.create 64 in
  Hashtbl.iter
    (fun k (r : March_caps.Cap_rows.row) -> Hashtbl.replace tbl k r.caps)
    (March_caps.Cap_rows.solve ~with_rows:false ~scopes:v.cv_scopes ~mods:v.cv_mods
       ~own_caps:v.cv_own ~refs:v.cv_refs ~seeds:(Hashtbl.create 1) ());
  tbl

let full_solve_of_view (v : closure_view) : (string, string list) Hashtbl.t =
  match v.cv_full with
  | Some t -> t
  | None ->
    incr closure_fallbacks;
    let t = solve_view v in
    v.cv_full <- Some t;
    t

let closure_value_set (caps : string list) : string list =
  March_caps.Cap_lattice.normalize (List.sort_uniq compare caps)

(* Fill [cv_value] for every key [root] reaches (Tarjan, recursive: the
   graph's depth is bounded by its key count, and OCaml 5 stacks grow). *)
let walk_closure (v : closure_view) (root : string) : unit =
  let index = Hashtbl.create 64 and low = Hashtbl.create 64 in
  let on_stack = Hashtbl.create 64 in
  let stack = ref [] and next = ref 0 in
  let resolve owner r =
    match March_caps.Cap_rows.resolve_ref ~scopes:v.cv_scopes ~mods:v.cv_mods
            v.cv_known owner r with
    | Some k when not (Hashtbl.mem v.cv_own k) ->
      (* [k] is refs-only: see the comment above [closure_view]. *)
      Hashtbl.remove v.cv_known k;
      let without =
        March_caps.Cap_rows.resolve_ref ~scopes:v.cv_scopes ~mods:v.cv_mods
          v.cv_known owner r in
      Hashtbl.replace v.cv_known k ();
      if without <> None then raise Closure_order_dependent;
      Some k
    | res -> res
  in
  let rec visit n =
    Hashtbl.replace index n !next;
    Hashtbl.replace low n !next;
    incr next;
    stack := n :: !stack;
    Hashtbl.replace on_stack n ();
    let succs =
      List.filter_map (resolve n)
        (Option.value ~default:[] (Hashtbl.find_opt v.cv_refs n)) in
    List.iter (fun m ->
        if Hashtbl.mem v.cv_value m then ()
        else if not (Hashtbl.mem index m) then begin
          visit m;
          Hashtbl.replace low n (min (Hashtbl.find low n) (Hashtbl.find low m))
        end else if Hashtbl.mem on_stack m then
          Hashtbl.replace low n (min (Hashtbl.find low n) (Hashtbl.find index m)))
      succs;
    if Hashtbl.find low n = Hashtbl.find index n then begin
      (* [n] roots a component: pop it, and give every member the union of
         the members' own caps and the values of the edges leaving it. *)
      let rec pop acc = match !stack with
        | m :: rest ->
          stack := rest;
          Hashtbl.remove on_stack m;
          if m = n then m :: acc else pop (m :: acc)
        | [] -> acc
      in
      let members = pop [] in
      let caps =
        List.concat_map (fun m ->
            Option.value ~default:[] (Hashtbl.find_opt v.cv_own m)
            @ List.concat_map (fun s ->
                match Hashtbl.find_opt v.cv_value s with
                | Some c -> c
                | None -> [] (* a member of this component *))
              (List.filter_map (resolve m)
                 (Option.value ~default:[] (Hashtbl.find_opt v.cv_refs m))))
          members
        |> closure_value_set
      in
      List.iter (fun m -> Hashtbl.replace v.cv_value m caps) members
    end
  in
  if not (Hashtbl.mem v.cv_value root) then visit root

let closure_find_walked (v : closure_view) (key : string) : string list option =
  match v.cv_full with
  | Some t -> Hashtbl.find_opt t key
  | None ->
    let own = Hashtbl.find_opt v.cv_own key in
    if not (Hashtbl.mem v.cv_refs key) then own
    else
      match (try walk_closure v key; None with Closure_order_dependent -> Some ()) with
      | Some () -> Hashtbl.find_opt (full_solve_of_view v) key
      | None ->
        let value = Hashtbl.find v.cv_value key in
        match own with
        | Some own when List.sort compare value = List.sort compare own -> Some own
        | Some _ -> Some value
        | None -> if value = [] then None else Some value

(** [closure_find v key] is [Hashtbl.find_opt full key], where [full] is
    [fn_transitive_capability_closures_tbl] over [v]'s tables. *)
let closure_find (v : closure_view) (key : string) : string list option =
  incr closure_lookups;
  let r = closure_find_walked v key in
  if Lazy.force closure_verify then begin
    let full =
      match v.cv_full, v.cv_check with
      | Some t, _ | None, Some t -> t
      | None, None -> let t = solve_view v in v.cv_check <- Some t; t
    in
    let expected = Hashtbl.find_opt full key in
    if r <> expected then
      failwith (Printf.sprintf
                  "capability closure view disagrees with the full solve on %S" key)
  end;
  r

let last_closure_view : (Obj.t * Obj.t * Obj.t * Obj.t * int * closure_view) option ref =
  ref None

(** The closure view of [env]'s tables as they are now. *)
let closure_view_of (env : env) : closure_view =
  register_closure_stats ();
  let key = (Obj.repr env.fn_scopes, Obj.repr env.module_scopes,
             Obj.repr env.own_cap_closures, Obj.repr env.fn_refs) in
  let gen = !cap_solve_generation in
  match !last_closure_view with
  | Some (a, b, c, d, g, v)
    when (let (a', b', c', d') = key in
          a == a' && b == b' && c == c' && d == d') && g = gen -> v
  | _ ->
    incr closure_views;
    let own = Hashtbl.copy env.own_cap_closures and refs = Hashtbl.copy env.fn_refs in
    let known = Hashtbl.create (Hashtbl.length own + 64) in
    Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) own;
    Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) refs;
    let v = {
      cv_scopes = Hashtbl.copy env.fn_scopes;
      cv_mods = Hashtbl.copy env.module_scopes;
      cv_own = own; cv_refs = refs; cv_known = known;
      cv_value = Hashtbl.create 256; cv_full = None; cv_check = None;
    } in
    let (a, b, c, d) = key in
    last_closure_view := Some (a, b, c, d, gen, v);
    v

(** The names of its module that the import written at [sp] has served so far.
    Read as soon as the importing module is checked: the tracker matches bare
    names, so a use of the same name in a later module would count too. *)
let import_used_names (env : env) (sp : Ast.span) : string list =
  List.concat_map (fun ie ->
      if ie.ie_span.Ast.file = sp.Ast.file
      && ie.ie_span.Ast.start_line >= sp.Ast.start_line
      && ie.ie_span.Ast.end_line <= sp.Ast.end_line
      then Hashtbl.fold (fun k () acc -> k :: acc) ie.ie_used_names []
      else []) !(env.import_tracker)

(** [check_module_needs env mod_name decls] validates capability declarations for a module:
    1. Every Cap(X) in any function signature must be covered by a [needs] declaration.
    2. Every [needs X] must be used by at least one function.

    [cap_qname_prefix] is the fully-accumulated dotted path (from
    [env.cap_qual_prefix] extended by [mod_name.txt], or [mod_name.txt] alone
    at the entry module) used ONLY to key [env.cap_closures] so it matches
    TIR's fully-qualified function-name convention (see [lib/tir/lower.ml]'s
    [mod_prefix]). [mod_name] itself continues to be used for all
    diagnostics/messages and the [proof_caps] self-declaration check below,
    unchanged. *)
(* ── Path-scoped capability checking ──────────────────────────────────

   Which builtins take a FILESYSTEM PATH, and at which argument.  Verified
   against the signature table: the read/write builtins and the opens
   ([file_open], [file_open_write], [dir_open], [dir_open_write], [csv_open])
   take the path at argument 0, and [file_rename] and [file_copy] take two
   paths.  Everything that acts on an open file or directory instead
   ([file_read_line], [file_read_chunk], [file_write_handle], [file_seek],
   [csv_next_row], and [file_open_at] / [dir_list_at] beneath a held File.Dir)
   gets no path check here: since ocap phase 2 a handle is unforgeable, so
   user code holds a File.Handle or File.Dir only from an open (the raw
   Int-descriptor builtins are stdlib-only), and [File.open_in] refuses a
   relative path that leaves the directory.  The check is on a literal path
   only, at a call of one of these builtins or of its stdlib entry point
   ([path_arg_entries]: File.read, File.open, Csv.read_all, ...); a computed
   path is left to the run-time check. *)
let path_arg_builtins : (string * int list) list = March_caps.Path_ops.builtin_indices

(* The stdlib entry points of those builtins (`File.read` for [file_read],
   `Csv.read_all` for [csv_open], ...), each keyed to its builtin so the
   capability and the scope are looked up exactly as for a direct call
   ([March_caps.Path_ops.entries]).  Since ocap phase 4 (Task 8) user code may
   not call the raw builtins at all, so these are where a literal path is
   seen.  A computed path at the same call sites is checked at run time: by
   the authority in force, and, in a module whose own `needs` scopes the
   capability, against that scope ([March_desugar.Desugar_mod_scope]). *)
let path_arg_entries : (string * (string * int list)) list =
  List.map (fun (e, (b, ps)) -> (e, (b, List.map fst ps))) March_caps.Path_ops.entries

(* Literal path arguments at capability-builtin call sites.
   Deliberately only LITERALS: a computed path is left to runtime enforcement
   rather than guessed at.  Reporting only definite violations matches the
   refinement checker's existing stance, and keeps this out of Z3's string
   theory, which refine_check.ml explicitly stays clear of. *)
let rec literal_path_uses (acc : (string * string * Ast.span) list)
    (e : Ast.expr) : (string * string * Ast.span) list =
  let callee = function
    | Ast.EVar fn ->
      (match List.assoc_opt fn.Ast.txt path_arg_builtins with
       | Some idxs -> Some (fn.Ast.txt, idxs)
       | None -> List.assoc_opt fn.Ast.txt path_arg_entries)
    | Ast.EField (Ast.EVar m, fn, _) | Ast.EField (Ast.ECon (m, [], _), fn, _) ->
      List.assoc_opt (m.Ast.txt ^ "." ^ fn.Ast.txt) path_arg_entries
    | _ -> None in
  let acc =
    match e with
    | Ast.EApp (f, args, _) ->
      (match callee f with
       | None -> acc
       | Some (builtin, idxs) ->
         List.fold_left (fun a i ->
             match List.nth_opt args i with
             | Some (Ast.ELit (Ast.LitString path, sp)) ->
               (builtin, path, sp) :: a
             | _ -> a)
           acc idxs)
    | _ -> acc
  in
  match e with
  | Ast.EApp (f, args, _) ->
    List.fold_left literal_path_uses (literal_path_uses acc f) args
  | Ast.ELet (b, _) -> literal_path_uses acc b.Ast.bind_expr
  | Ast.EBlock (es, _) -> List.fold_left literal_path_uses acc es
  | Ast.EMatch (sc, brs, _) ->
    let acc = literal_path_uses acc sc in
    List.fold_left (fun a br -> literal_path_uses a br.Ast.branch_body) acc brs
  | Ast.ERestrict (es, b, _) ->
    List.fold_left literal_path_uses acc (es @ [ b ])
  | Ast.EMock (es, h, b, _) ->
    List.fold_left literal_path_uses acc (es @ [ h; b ])
  | Ast.EIf (c, t, f, _) ->
    literal_path_uses (literal_path_uses (literal_path_uses acc c) t) f
  | Ast.EPipe (x, y, _) | Ast.ESend (x, y, _) ->
    literal_path_uses (literal_path_uses acc x) y
  | Ast.ETuple (es, _) | Ast.EAtom (_, es, _) | Ast.ECon (_, es, _) ->
    List.fold_left literal_path_uses acc es
  | Ast.ERecord (fs, _) ->
    List.fold_left (fun a (_, e) -> literal_path_uses a e) acc fs
  | Ast.ERecordUpdate (e, fs, _) ->
    List.fold_left (fun a (_, e) -> literal_path_uses a e) (literal_path_uses acc e) fs
  | Ast.EField (e, _, _) | Ast.EAnnot (e, _, _)
  | Ast.ESpawn (e, _) | Ast.EAssert (e, _) -> literal_path_uses acc e
  | Ast.ELam (_, b, _) | Ast.ELetFn (_, _, _, b, _) -> literal_path_uses acc b
  | _ -> acc

(* ── Name-scoped capability checking (ocap p2b, spec §6) ──────────────

   Which calls turn a NAME into authority, the capability that judges the
   name, and the argument it sits at.  These are the stdlib WRAPPER names:
   since ocap phase 2 (Task 10) user code reaches the registry lookups and
   the named tables only through them.  The raw builtins user code can still
   name are listed too, so a direct call is no way around the scope.  This is
   the wrapper-level scan the path scopes do not have yet
   (specs/progress/2026-11-12-path-scope-not-checked-at-wrappers.md): the
   wrappers pass the name straight through, so the literal at the call site
   is the name the operation uses. *)
let name_arg_fns : (string * (string * int)) list = [
  ("Vault.new", ("IO.Mut", 0)); ("Vault.open", ("IO.Mut", 0));
  ("Vault.whereis", ("IO.Mut", 0));
  (* The namespaced entries open the table named by their first argument
     (`ns_drop` through vault_whereis): the same name space. *)
  ("Vault.ns_set", ("IO.Mut", 0)); ("Vault.ns_get", ("IO.Mut", 0));
  ("Vault.ns_drop", ("IO.Mut", 0));
  (* The one other stdlib function that passes a caller's table name
     straight to a Vault open (`Vault.open(name)`). *)
  ("Config.new_store", ("IO.Mut", 0));
  ("vault_acquire_typed", ("IO.Mut", 0));
  ("vault_new", ("IO.Mut", 0)); ("vault_whereis", ("IO.Mut", 0));
  ("vault_ns_set", ("IO.Mut", 0)); ("vault_ns_get", ("IO.Mut", 0));
  ("vault_ns_drop", ("IO.Mut", 0));
  ("Actor.register", ("IO.Registry", 1)); ("Actor.unregister", ("IO.Registry", 0));
  ("Actor.whereis", ("IO.Registry", 1));
  (* The raw builtins take the name FIRST except actor_register, whose
     March-level order is (pid, name) like the wrapper's. *)
  ("actor_register", ("IO.Registry", 1)); ("actor_unregister", ("IO.Registry", 0));
  ("actor_whereis", ("IO.Registry", 0));
]

(* Listing every registered name exceeds any name scope. *)
let name_listing_fns : (string * string) list = [
  ("Actor.registered", "IO.Registry"); ("actor_registered", "IO.Registry");
]

type name_use =
  | NameLit of string * string * string * Ast.span
      (** function, capability, literal name, span of the literal *)
  | NameComputed of string * string * Ast.expr * Ast.span
      (** function, capability, the name expression, its call's span *)
  | NameListing of string * string * Ast.span
  | NameFnValue of string * string * Ast.span
      (** a name-taking function used as a value: its calls are out of sight *)

(* A short rendering of a computed name for the diagnostic.  Only the shapes
   a name is usually built from; anything else is "this name". *)
let rec show_name_expr (depth : int) (e : Ast.expr) : string option =
  if depth > 3 then None
  else
    match e with
    | Ast.ELit (Ast.LitString s, _) -> Some (March_caps.Name_scope.quote s)
    | Ast.ELit (Ast.LitInt n, _) -> Some (string_of_int n)
    | Ast.EVar n -> Some n.Ast.txt
    | Ast.EField (inner, f, _) ->
      Option.map (fun i -> i ^ "." ^ f.Ast.txt) (show_name_expr (depth + 1) inner)
    | Ast.EApp (Ast.EVar op, [ a; b ], _)
      when op.Ast.txt <> ""
           && (match op.Ast.txt.[0] with
               | 'a' .. 'z' | 'A' .. 'Z' | '_' -> false
               | _ -> true) -> (
        match (show_name_expr (depth + 1) a, show_name_expr (depth + 1) b) with
        | Some x, Some y -> Some (Printf.sprintf "%s %s %s" x op.Ast.txt y)
        | _ -> None)
    | Ast.EApp (Ast.EVar f, args, _) ->
      let shown = List.map (show_name_expr (depth + 1)) args in
      if List.for_all Option.is_some shown then
        Some (Printf.sprintf "%s(%s)" f.Ast.txt
                (String.concat ", " (List.filter_map Fun.id shown)))
      else None
    | _ -> None

(* Every name use in an expression.  Exhaustive over [Ast.expr] on purpose,
   like [March_ast.Calls.calls_in_expr]: a form added later is a compile
   error here rather than a place a call slips past the scope. *)
let rec name_uses ?(resolve = Fun.id) (acc : name_use list) (e : Ast.expr)
    : name_use list =
  let go = name_uses ~resolve in
  let callee_name = function
    | Ast.EVar fn -> Some (resolve fn.Ast.txt, fn.Ast.span)
    | Ast.EField (Ast.EVar m, fn, _) | Ast.EField (Ast.ECon (m, [], _), fn, _) ->
      Some (resolve (m.Ast.txt ^ "." ^ fn.Ast.txt), fn.Ast.span)
    | _ -> None
  in
  match e with
  | Ast.EApp (f, args, sp) -> (
    let args_acc () = List.fold_left go acc args in
    match callee_name f with
    | Some (name, _) when List.mem_assoc name name_arg_fns ->
      let cap, idx = List.assoc name name_arg_fns in
      let acc =
        match List.nth_opt args idx with
        | Some (Ast.ELit (Ast.LitString s, lsp)) -> NameLit (name, cap, s, lsp) :: acc
        | Some arg -> NameComputed (name, cap, arg, sp) :: acc
        (* Too few arguments: the type checker reports the arity, and the
           name is not in sight, so fail closed rather than say nothing. *)
        | None -> NameFnValue (name, cap, sp) :: acc
      in
      List.fold_left go acc args
    | Some (name, nsp) when List.mem_assoc name name_listing_fns ->
      List.fold_left go (NameListing (name, List.assoc name name_listing_fns, nsp) :: acc) args
    | Some _ -> args_acc ()
    | None -> List.fold_left go (go acc f) args)
  | Ast.EVar fn -> (
    let q = resolve fn.Ast.txt in
    match List.assoc_opt q name_arg_fns with
    | Some (cap, _) -> NameFnValue (q, cap, fn.Ast.span) :: acc
    | None -> (
      match List.assoc_opt q name_listing_fns with
      | Some cap -> NameListing (q, cap, fn.Ast.span) :: acc
      | None -> acc))
  | Ast.EField (Ast.EVar m, fn, sp) | Ast.EField (Ast.ECon (m, [], _), fn, sp) -> (
    let q = resolve (m.Ast.txt ^ "." ^ fn.Ast.txt) in
    match List.assoc_opt q name_arg_fns with
    | Some (cap, _) -> NameFnValue (q, cap, sp) :: acc
    | None -> (
      match List.assoc_opt q name_listing_fns with
      | Some cap -> NameListing (q, cap, sp) :: acc
      | None -> acc))
  | Ast.ECon (_, args, _) | Ast.ETuple (args, _) | Ast.EAtom (_, args, _)
  | Ast.EBlock (args, _) -> List.fold_left go acc args
  | Ast.ELam (_, body, _) | Ast.ELetFn (_, _, _, body, _) -> go acc body
  | Ast.ELet (b, _) -> go acc b.Ast.bind_expr
  | Ast.EMatch (scrut, arms, _) ->
    List.fold_left (fun a arm ->
        let a = Option.fold ~none:a ~some:(go a) arm.Ast.branch_guard in
        go a arm.Ast.branch_body) (go acc scrut) arms
  | Ast.ERecord (fields, _) -> List.fold_left (fun a (_, ex) -> go a ex) acc fields
  | Ast.ERecordUpdate (base, fields, _) ->
    List.fold_left (fun a (_, ex) -> go a ex) (go acc base) fields
  | Ast.EField (inner, _, _) -> go acc inner
  | Ast.EIf (c, t, f, _) -> go (go (go acc c) t) f
  | Ast.ERestrict (es, b, _) -> go (List.fold_left go acc es) b
  | Ast.EMock (es, h, b, _) -> go (List.fold_left go acc (es @ [ h ])) b
  | Ast.ECond (arms, _) -> List.fold_left (fun a (c, b) -> go (go a c) b) acc arms
  | Ast.EPipe (a, b, _) | Ast.ESend (a, b, _) -> go (go acc a) b
  | Ast.ELetQ (_, a, b, _) | Ast.ELetStar (_, a, b, _) -> go (go acc a) b
  | Ast.EAnnot (ex, _, _) | Ast.ESpawn (ex, _) | Ast.EAssert (ex, _)
  | Ast.ESigil (_, ex, _) | Ast.ERefineMsg (ex, _, _) | Ast.EDbg (Some ex, _) -> go acc ex
  | Ast.EProof (p, _) -> List.fold_left go acc (Ast.proof_children p)
  | Ast.ELit _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> acc

(* The name-scopable kinds. *)
let name_scoped_kinds = [ "IO.Mut"; "IO.Registry" ]

(* [(capability, scope)] pairs from [needs] declarations. *)
let declared_scopes_of (decls : Ast.decl list) : (string * string option) list =
  List.concat_map (function
      | Ast.DNeeds (caps, _) ->
        List.map (fun (p, sc) ->
            (String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) p), sc)) caps
      | _ -> [])
    decls

(* The name scopes [declared] narrows [cap] to: [None] when nothing covers
   [cap] or an unscoped declaration does (any name), else the parsed scopes.
   An invalid scope was reported by the DNeeds check and is skipped; if every
   scope is invalid the result is [None], since judging names against it
   would only add noise. *)
let name_scopes_for (declared : (string * string option) list) (cap : string)
    : March_caps.Name_scope.t list option =
  let relevant = List.filter (fun (d, _) -> cap_subsumes d cap) declared in
  if relevant = [] || List.exists (fun (_, sc) -> sc = None) relevant then None
  else
    match
      List.filter_map (fun (d, sc) ->
          if d <> cap then None
          else Option.bind sc (fun s -> Result.to_option (March_caps.Name_scope.parse s)))
        relevant
    with
    | [] -> None
    | ss -> Some ss

let show_name_scopes cap ss =
  String.concat " and "
    (List.map (fun s -> "`" ^ March_caps.Name_scope.to_surface cap s ^ "`") ss)

(* Every expression of a module's OWN code, for the name scan.  Exhaustive
   over [Ast.decl], with no catch-all, for the same reason as [name_uses]:
   a declaration form added later is a compile error here rather than a body
   the scope never sees (impl methods were missed that way once).  A nested
   [DMod] is not walked: it is judged by its own [check_module_needs] call,
   against its own [needs]. *)
let rec module_own_exprs (decls : Ast.decl list) : Ast.expr list =
  let of_fn (def : Ast.fn_def) =
    List.concat_map (fun (c : Ast.fn_clause) ->
        (* a default argument moved into an arity-mangled [f$N] body
           at desugar, which this walk sees as its own [DFn] *)
        c.Ast.fc_body :: Option.to_list c.Ast.fc_guard)
      def.Ast.fn_clauses
  in
  List.concat_map (function
      | Ast.DFn (def, _) -> of_fn def
      | Ast.DLet (_, b, _) -> [ b.Ast.bind_expr ]
      | Ast.DActor (_, _, a, _) ->
        a.Ast.actor_init
        :: List.map (fun (h : Ast.actor_handler) -> h.Ast.ah_body)
             (Ast.actor_body_handlers a)
      | Ast.DImpl (idef, _) -> List.concat_map (fun (_, fd) -> of_fn fd) idef.Ast.impl_methods
      | Ast.DInterface (idef, _) ->
        List.filter_map (fun (m : Ast.method_decl) -> m.Ast.md_default) idef.Ast.iface_methods
      | Ast.DApp (a, _) ->
        a.Ast.app_body :: (Option.to_list a.Ast.app_on_start @ Option.to_list a.Ast.app_on_stop)
      | Ast.DTest (t, _) -> [ t.Ast.test_body ]
      | Ast.DDescribe (_, inner, _) -> module_own_exprs inner
      | Ast.DSetup (e, _) | Ast.DSetupAll (e, _) -> [ e ]
      | Ast.DMod _ | Ast.DType _ | Ast.DProtocol _ | Ast.DSig _ | Ast.DExtern _
      | Ast.DUse _ | Ast.DAlias _ | Ast.DNeeds _ | Ast.DProofCap _ | Ast.DOpts _
      | Ast.DAlwaysLinearType _ | Ast.DTransitions _ | Ast.DDeriving _
      | Ast.DSatisfy _ -> [])
    decls

(* [check_name_scopes env ~nested decls] judges every name use in a module's
   own code against the module's OWN name scopes (its [DNeeds] among
   [decls], not [env.mod_need_scopes], which for a nested module still holds
   the enclosing module's: specs/progress/2026-11-10-nested-path-scope-unchecked.md).
   Quiet when the module has no declaration covering the capability (the
   ceiling reports that) or any unscoped one (any name is in scope).

   For a [nested] module, a name scope may not be wider than the NEAREST
   enclosing module's that declares the capability ([env.need_scope_stack],
   innermost first): otherwise `needs IO.Registry` in a nested module would
   undo the parent's `needs IO.Registry("logger")`, and a grandchild could
   widen back past its parent's narrower scope to the grandparent's.  Each
   level was itself judged against the one above it, so the nearest is the
   narrowest. *)
let check_name_scopes (env : env) ~(nested : bool) (decls : Ast.decl list) : unit =
  let declared = declared_scopes_of decls in
  if nested then
    List.iter (fun cap ->
        let nearest =
          List.find_opt (List.exists (fun (d, _) -> cap_subsumes d cap)) env.need_scope_stack in
        match Option.bind nearest (fun level -> name_scopes_for level cap) with
        | None -> ()
        | Some parent ->
          let merged =
            { March_caps.Name_scope.names = List.concat_map (fun s -> s.March_caps.Name_scope.names) parent;
              prefixes = List.concat_map (fun s -> s.March_caps.Name_scope.prefixes) parent }
          in
          let relevant = List.exists (fun (d, _) -> cap_subsumes d cap) declared in
          let own = name_scopes_for declared cap in
          let own_merged =
            Option.map (fun ss ->
                { March_caps.Name_scope.names = List.concat_map (fun s -> s.March_caps.Name_scope.names) ss;
                  prefixes = List.concat_map (fun s -> s.March_caps.Name_scope.prefixes) ss })
              own
          in
          if relevant && not (March_caps.Name_scope.subsumes (Some merged) own_merged) then begin
            let sp =
              List.find_map (function
                  | Ast.DNeeds (caps, sp)
                    when List.exists (fun (p, _) ->
                        cap_subsumes
                          (String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) p))
                          cap) caps -> Some sp
                  | _ -> None)
                decls
            in
            match sp with
            | Some sp when not (span_is_stdlib sp) ->
              Err.error ~code:Err.Code.cap_scope_violation env.errors ~span:sp
                (Printf.sprintf
                   "This `needs` gives %s, which is wider than the enclosing \
                    module's %s.\n\
                    hint: a nested module may narrow a name scope, never widen \
                    it; declare a scope within the enclosing one."
                   (match own with
                    | None -> Printf.sprintf "`%s` for any name" cap
                    | Some ss -> show_name_scopes cap ss)
                   (show_name_scopes cap parent))
            | _ -> ()
          end)
      name_scoped_kinds;
  (* A literal `__march.` table name is the standard library's own (the
     run-time refusal in [Vault.acquire] is the backstop for a computed one
     or another spelling); refused whatever the module's IO.Mut scope. *)
  List.iter (function
      | NameLit (_, "IO.Mut", s, lsp)
        when String.length s >= 8 && String.sub s 0 8 = "__march." && not (span_is_stdlib lsp) ->
        Err.error ~code:Err.Code.cap_reserved_name env.errors ~span:lsp
          "`__march.` names are reserved for the standard library's own tables; choose another name."
      | _ -> ())
    (List.fold_left (name_uses ~resolve:Fun.id) [] (module_own_exprs decls));
  let scopes_for cap : (string * March_caps.Name_scope.t list) option =
    Option.map (fun ss -> (show_name_scopes cap ss, ss)) (name_scopes_for declared cap)
  in
  if List.exists (fun (_, sc) -> sc <> None) declared then begin
    (* `alias Actor, as: A` makes `A.register` the wrapper.  The module's own
       aliases are resolved by spelling; an alias from an enclosing module is
       found because the alias binds the very same scheme value under the
       short name ([Typecheck] [DAlias] arm). *)
    let local_aliases =
      List.filter_map (function
          | Ast.DAlias (ad, _) ->
            Some (ad.Ast.alias_name.Ast.txt,
                  String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ad.Ast.alias_path))
          | _ -> None)
        decls
    in
    let table_keys = List.map fst name_arg_fns @ List.map fst name_listing_fns in
    let resolve (q : string) : string =
      if List.mem q table_keys then q
      else
        match String.index_opt q '.' with
        | None -> q
        | Some i ->
          let head = String.sub q 0 i and rest = String.sub q (i + 1) (String.length q - i - 1) in
          let by_alias =
            Option.map (fun long -> long ^ "." ^ rest) (List.assoc_opt head local_aliases)
          in
          match by_alias with
          | Some q' when List.mem q' table_keys -> q'
          | _ -> (
            match StrMap.find_opt q env.vars with
            | None -> q
            | Some sch ->
              match
                List.find_opt (fun k ->
                    String.contains k '.'
                    && (match StrMap.find_opt k env.vars with
                        | Some sch' -> sch' == sch
                        | None -> false))
                  table_keys
              with
              | Some k -> k
              | None -> q)
    in
    let uses = List.rev (List.fold_left (name_uses ~resolve) [] (module_own_exprs decls)) in
    List.iter (fun use ->
        match use with
        | NameLit (fn, cap, name, sp) -> (
          match scopes_for cap with
          | Some (shown, ss)
            when not (List.exists (fun s -> March_caps.Name_scope.admits s name) ss) ->
            Err.error ~code:Err.Code.cap_scope_violation env.errors ~span:sp
              (Printf.sprintf
                 "`%s` is scoped to %s, but `%s` uses the name `%s`, which is \
                  outside it.\n\
                  hint: widen the scope in `needs`, or use a name within it."
                 cap shown fn name)
          | _ -> ())
        | NameComputed (fn, cap, arg, sp) -> (
          match scopes_for cap with
          | Some (shown, _) ->
            Err.error ~code:Err.Code.cap_scope_violation env.errors ~span:sp
              (Printf.sprintf
                 "`%s` is given a computed name: cannot prove %s is within %s; \
                  the check at run time arrives with phase 4.\n\
                  hint: pass a literal name within the scope, or widen the \
                  scope in `needs`."
                 fn
                 (match show_name_expr 0 arg with
                  | Some s -> "`" ^ s ^ "`"
                  | None -> "this name")
                 shown)
          | None -> ())
        | NameListing (fn, cap, sp) -> (
          match scopes_for cap with
          | Some (shown, _) ->
            Err.error ~code:Err.Code.cap_scope_violation env.errors ~span:sp
              (Printf.sprintf
                 "`%s` lists every name, which exceeds %s.\n\
                  hint: listing needs an unscoped `needs %s`."
                 fn shown cap)
          | None -> ())
        | NameFnValue (fn, cap, sp) -> (
          match scopes_for cap with
          | Some (shown, _) ->
            Err.error ~code:Err.Code.cap_scope_violation env.errors ~span:sp
              (Printf.sprintf
                 "`%s` is used as a value, so the names it is called with are \
                  out of sight: cannot prove they are within %s; the check at \
                  run time arrives with phase 4.\n\
                  hint: call it directly with a literal name."
                 fn shown)
          | None -> ()))
      uses
  end

(* Check 2's "declared but no function requires" warning, shared by
   [check_module_needs] and [check_deferred_imports]. *)
let warn_unused_needs (env : env) (mod_name : string) (need : string) (need_sp : Ast.span) : unit =
  Err.warning_with_fix ~code:Err.Code.unused_needs env.errors ~span:need_sp
    ~fix:(Err.FDelete {
      start_line = need_sp.March_ast.Ast.start_line;
      end_line   = need_sp.March_ast.Ast.end_line })
    (render_parts [
      MPText "Module "; MPCode mod_name; MPText " declares ";
      MPCode ("needs " ^ need); MPText " but no function requires ";
      MPCode ("Cap(" ^ need ^ ")"); MPText " or a sub-capability.";
      MPBreak; MPText "help: remove the unused capability declaration." ])

(* A `needs` wider than the module's code: [needs IO] over functions that only
   read files.  [narrower] is what to declare instead; [[]] means the module's
   other `needs` lines already cover it.  The fix rewrites the whole clause, so
   it is offered only when the clause can be written back exactly ([rest], its
   other entries, carry no scope). *)
let hint_wide_needs (env : env) (mod_name : string) (need : string) (need_sp : Ast.span)
    ~(narrower : string list) ~(rest : string list option) : unit =
  let message =
    render_parts
      ([ MPText "Module "; MPCode mod_name; MPText " declares "; MPCode ("needs " ^ need);
         MPText ", which is wider than its code uses."; MPBreak ]
       @ (match narrower with
          | [] ->
            [ MPText "help: remove "; MPCode need;
              MPText "; the module's other "; MPCode "needs"; MPText " cover everything it does." ]
          | caps ->
            [ MPText "help: declare "; MPCode ("needs " ^ String.concat ", " caps); MPText " instead." ]))
  in
  let fix =
    match rest with
    | None -> None
    | Some rest ->
      Some (Err.fix
              (match rest @ narrower with
               | [] ->
                 Err.FDelete { start_line = need_sp.Ast.start_line; end_line = need_sp.Ast.end_line }
               | caps -> Err.FReplace { span = need_sp; text = "needs " ^ String.concat ", " caps }))
  in
  Err.report env.errors
    { Err.severity = Err.Hint; span = need_sp; message; labels = []; notes = [];
      code = Err.Code.wide_needs; fix }

(* An [impl]'s target type, keyed the way lib/tir/lower.ml keys it when it
   builds the [Iface$Ty.method] mangled symbol — same four cases, same
   arity-keyed tuple spelling.

   NOT a full mirror, deliberately: lower.ml additionally applies a
   COLLISION-CONDITIONAL module qualification (lower.ml:1299-1301) when a
   short type name is declared more than once in the program, so two impls of
   a general interface for same-short-named types get distinct symbols. This
   key does not reproduce that, so two such impls in ONE module would share a
   cap-closure key and their capabilities would merge. Harmless today —
   nothing cross-references the TIR symbol from here, and the merge is a
   union within a single module's own impls — but it is the one place where
   these two manglings can disagree. *)
let impl_ty_key (t : Ast.ty) : string =
  match t with
  | Ast.TyCon (n, _) -> n.Ast.txt
  | Ast.TyTuple tys -> Printf.sprintf "$Tuple%d" (List.length tys)
  | Ast.TyRecord _ -> "$Record"
  | _ -> "$Unknown"

let check_module_needs (env : env) (mod_name : Ast.name)
    ~(cap_qname_prefix : string) (decls : Ast.decl list) =
  (* [cap_qname_prefix] carries no trailing dot (e.g. "", "Lib", "Lib.Sub").
     Build the fully-qualified cap-closure key for a function/extern name,
     omitting the leading dot when the prefix is empty (top-level function of
     the entry module) — matching TIR's [mod_prefix ^ name] convention where
     [mod_prefix] is "" at the entry level. *)
  let cap_qname (leaf_name : string) : string =
    if cap_qname_prefix = "" then leaf_name
    else cap_qname_prefix ^ "." ^ leaf_name
  in
  (* Dependency grants (ocap phase 6, decision 10): a module whose file lies
     in a granted package is noted, so [Typecheck.check_dep_grants] can tell
     which capability keys are the package's.  The entry module never is
     (the resolver refuses a granted root around the entry).  Without a
     grants file this reads nothing. *)
  let grant_pkg =
    if cap_qname_prefix = "" || March_caps.Dep_grants.active () = [] then None
    else
      Option.map (fun (g : March_caps.Dep_grants.grant) -> g.March_caps.Dep_grants.g_pkg)
        (March_caps.Dep_grants.package_of_file mod_name.Ast.span.Ast.file)
  in
  Option.iter (fun p -> Hashtbl.replace env.grant_module_pkgs cap_qname_prefix p) grant_pkg;
  (* Nested grants: the package root of every module, so the check of an
     edge A -> B can tell A's keys and B's apart. *)
  let nested = March_caps.Dep_grants.edges () <> [] in
  if nested && cap_qname_prefix <> "" then
    Option.iter (fun r -> Hashtbl.replace env.edge_module_roots cap_qname_prefix r)
      (March_caps.Dep_grants.owner_of_file mod_name.Ast.span.Ast.file);
  (* Every module's imports and aliases: a call may name a function through
     either, and the capability rows resolve it with them
     ([Cap_rows.resolve_ref ~mods]). *)
  begin
    let path ns = String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ns) in
    let uses = List.filter_map (function
        | Ast.DUse (ud, _) -> Some (path ud.Ast.use_path) | _ -> None) decls in
    let aliases = List.filter_map (function
        | Ast.DAlias (ad, _) -> Some (ad.Ast.alias_name.Ast.txt, path ad.Ast.alias_path)
        | _ -> None) decls in
    let u0, a0 =
      Option.value ~default:([], []) (Hashtbl.find_opt env.module_scopes cap_qname_prefix) in
    cap_tbl_replace env.module_scopes cap_qname_prefix (u0 @ uses, a0 @ aliases)
  end;
  let declared_needs = List.concat_map (function
    | Ast.DNeeds (caps, _) -> List.map (fun (p, _) -> cap_path_of_names p) caps
    | _ -> []
  ) decls in
  (* Check 0: every `needs X` must name a real capability.  The lattice is
     closed, so an `IO`-rooted path not in it (wrong case, a typo) or a bare
     leaf standing in for a real capability (`needs Network`) is definitely
     wrong and is rejected eagerly with a did-you-mean, rather than silently
     accepted and surfacing later as an unrelated "no function requires it"
     unused-capability warning or a missing-`needs` error somewhere else.
     FFI capability roots (e.g. `LibC`) are deliberately outside the lattice
     and stay legal — see [March_caps.Cap_lattice.suggest_cap]. *)
  (* Capability paths Check 0 rejects as unknown.  Check 2 (unused `needs`,
     below) must skip these: a module with a typo'd `needs Network` used to
     get BOTH "not a known capability, did you mean `IO.Network`?" AND
     "declares `needs Network` but no function requires it — help: remove
     the unused capability declaration" for the very same line — directly
     opposing advice (fix the name vs. delete the line) on a check that
     already fixed this exact class of contradiction once between the
     ceiling and Check 2 (see the comment at Check 2's [own_transitive_caps]
     above). A capability Check 0 has already rejected is never "unused" in
     any meaningful sense — it was never a real capability to use. *)
  let unknown_needs = ref [] in
  List.iter (function
    | Ast.DNeeds (caps, sp) ->
      List.iter (fun (path, _scope) ->
        let cap_path = cap_path_of_names path in
        match March_caps.Cap_lattice.suggest_cap cap_path with
        | None -> ()
        | Some known ->
          unknown_needs := cap_path :: !unknown_needs;
          Err.error_with_fix ~code:Err.Code.unknown_capability env.errors ~span:sp
            ~fix:(Err.FReplace { span = sp; text = "needs " ^ known })
            (Printf.sprintf
               "`%s` is not a known capability.\n\
                help: did you mean `%s`?"
               cap_path known)
      ) caps
    | _ -> ()
  ) decls;
  let unknown_needs = !unknown_needs in
  (* A declared per-function bound (`fn f(x) needs IO.Console do`), on a
     function or an impl method.  Each path must be a real capability and must
     lie within this module's `needs`: the module bounds every function in it,
     so a function bound wider than the module would claim authority nothing
     grants.  The bound itself is held against the function's row by
     [Typecheck.check_fn_bounds] once every module's closure is complete. *)
  let unknown_bound_cap ~(span : Ast.span) (c : string) : bool =
    match March_caps.Cap_lattice.suggest_cap c with
    | Some known ->
      Err.error ~code:Err.Code.unknown_capability env.errors ~span
        (Printf.sprintf
           "`%s` is not a known capability.\n\
            help: did you mean `%s`?" c known);
      true
    | None -> false
  in
  let record_fn_bound ?(origin = Fn_decl) ~(qname : string) (def : Ast.fn_def) : unit =
    match def.Ast.fn_needs with
    | None -> ()
    | Some (paths, nsp) ->
      validate_cap_scopes env.errors ~sp:nsp paths;
      (* A scope is a run-time limit (ocap phase 4); statically the bound
         is its paths. *)
      let bound = List.map (fun (p, _) -> cap_path_of_names p) paths in
      List.iter
        (fun c ->
           if unknown_bound_cap ~span:nsp c then ()
           else
             if not (List.exists (fun n -> cap_subsumes n c) declared_needs) then
               Err.error ~code:Err.Code.cap_bound_needs env.errors ~span:nsp
                 (Printf.sprintf
                    "`%s` is bounded by `needs %s`, but the module does not \
                     declare `needs %s`. A function's bound must lie within its \
                     module's `needs`.\n\
                     help: add `needs %s` to the module, or narrow the bound."
                    def.Ast.fn_name.txt (String.concat ", " bound) c c))
        bound;
      (* The top-level `main`'s clause is the program's request: its reach is
         judged as its grant by [Typecheck.check_main_grant] (design §D3: at
         `main` the program is closed), so it is not a bound point too.  Since
         ocap phase 7b every program asks this way, and a bound point makes
         [check_fn_bounds] solve rows over the whole environment, which grows
         without limit in a long-lived env (the LSP, the property suite). *)
      (* Under `march check` (each file wrapped in a synthetic [LibCheck]
         module) a file's `main` is one level down, where [check_main_grant]
         does not see it; there its clause stays a bound point, so it is
         still judged. *)
      if not (qname = "main" && origin = Fn_decl) then
        Hashtbl.replace env.fn_bound_points qname
          { fb_caps = List.sort_uniq String.compare bound; fb_span = nsp;
            fb_site = def.Ast.fn_name.Ast.span; fb_origin = origin }
  in
  (* An interface method's bound limits OTHER modules' impls, so unlike a
     function's it need not lie within this module's [needs] (the impl's own
     module still needs the capability, which Check 4 enforces as usual); it
     must only name real capabilities.  It is recorded as the bound point of
     each impl method (and of the interface's default body) that declares no
     bound of its own; [check_fn_bounds] then holds that body's row under it.
     Nothing here touches a type, a constraint or a caller. *)
  let iface_method_bound (m : Ast.method_decl) : (string list * Ast.span) option =
    Option.map
      (fun (paths, nsp) ->
         (List.sort_uniq String.compare (List.map cap_path_of_names paths), nsp))
      m.Ast.md_needs
  in
  let record_iface_bound ~(qname : string) ~(iface : string) ~(impl_ty : string option)
      ~(site : Ast.span) (m : Ast.method_decl) : unit =
    match iface_method_bound m with
    | None -> ()
    | Some (bound, nsp) ->
      Hashtbl.replace env.fn_bound_points qname
        { fb_caps = bound; fb_span = nsp; fb_site = site;
          fb_origin = Iface_method { iface; impl_ty } }
  in
  (* The interface an [impl] names: this module's own declaration first, then
     the environment, which holds the built-ins and other modules' interfaces
     under both their qualified and short names. *)
  let find_interface (name : string) : Ast.interface_def option =
    match String.rindex_opt name '.' with
    | Some _ ->
      (* [impl A.Store(T)] names A's interface, even when this module declares
         a [Store] of its own: never fall back to a short-name match. *)
      (match StrMap.find_opt name env.interfaces with
       | Some idef -> Some idef
       | None ->
         StrMap.fold
           (fun k idef acc ->
              match acc with
              | Some _ -> acc
              | None ->
                let n = String.length name and l = String.length k in
                if l > n && String.sub k (l - n) n = name && k.[l - n - 1] = '.'
                then Some idef else None)
           env.interfaces None)
    | None ->
    let short = name in
    match
      List.find_map
        (function
          | Ast.DInterface (idef, _) when idef.Ast.iface_name.Ast.txt = short -> Some idef
          | _ -> None)
        decls
    with
    | Some idef -> Some idef
    | None ->
      (match StrMap.find_opt name env.interfaces with
       | Some idef -> Some idef
       | None -> StrMap.find_opt short env.interfaces)
  in
  (* See [locally_declared_names_of] for why a raw call-name match against
     [builtin_cap_table] must first check for module-local shadowing. *)
  let locally_declared_names = locally_declared_names_of decls in
  let cap_of_builtin_call (name : string) : string option =
    if Hashtbl.mem locally_declared_names name then None
    else List.assoc_opt name builtin_cap_table
  in
  (* Per-function inferred IO-capability closure (Phase5C-A.2): attributes the
     same cap data the checks below already compute to the owning function and
     records it into [env.cap_closures] for a later hot-deploy
     capability-manifest task. Purely additive bookkeeping — does not affect
     any Check 1/1b/1c/2/3/4/5/6 validation logic or diagnostics below.
     [record_fn_caps] is called as a side effect from within [used_caps],
     [body_cap_uses], and [extern_cap_uses] below (each of which already
     iterates [decls] and already computes sig/body/extern caps per-DFn or
     per-DExtern) rather than via a separate re-traversal, so no function body
     or signature is walked twice. Merge order across the three call sites
     doesn't matter: [record_fn_caps] always merges with whatever is already
     in [env.cap_closures] for that qualified name. *)
  (* ── Demand-driven import propagation ──────────────────────────────────
     What an `import M` / `use M` costs this module.

     It used to be M's WHOLE capability set: importing [List] to call [map]
     inherited [pmap]'s [IO.Spawn].  Now it is the union of the transitive
     capability closures of the functions this module actually REFERENCES from
     M — [record_use] recorded exactly those into [ie_used_names] as it
     resolved each [EVar].  This can only ever require LESS than before, so no
     module that compiles today can start failing.

     [trans_closures] is [lazy] because it runs a fixpoint over the whole
     program's reference graph: this must not be paid by the (many) modules
     that import nothing, and both consumers below share the one computation.

     FALLBACK: a referenced name with no closure entry falls back to
     [env.module_caps], i.e. exactly the pre-demand-driven module-granular
     answer, because reading "no entry" as "no capabilities" would silently
     drop enforcement.  Since 2026-08-06 [record_fn_caps] covers every
     declaration form that can hold an expression (see
     [fn_transitive_capability_closures_tbl]), so this branch is a DEFENSIVE
     backstop for a key-shape miss rather than a routinely exercised path —
     measured: with it instrumented it fires zero times across the whole
     run_compiler suite and across a --check sweep of stdlib/*.march,
     test/native/*.march and bench/*.march.  Do not read its survival as
     coverage for an uncovered declaration form; add the form instead.  The
     separate [[] -> mod_caps] early exit above still carries the live cases:
     an import that produced no tracker entry, and a cyclic module group whose
     importee has not been analyzed yet.

     The fallback is deliberately scoped to names in [ie_used_names] — names
     the index proved came from THIS import.  Applying it to every unresolved
     reference would catch every local and parameter and degenerate straight
     back to module granularity. *)
  let trans_closures = lazy (closure_view_of env) in
  let module_level_caps (imported : string) : string list =
    match List.assoc_opt imported env.module_caps with
    | None -> [] | Some req_caps -> req_caps
  in
  let import_required_caps (ud : Ast.use_decl) (sp : Ast.span) (imported : string)
    : string list =
    match module_level_caps imported with
    | [] ->
      (* The import required nothing before, so it requires nothing now.  The
         early exit is also what keeps this affordable: the fixpoint is never
         forced for the overwhelming majority of imports, whose target declares
         no [needs] at all. *)
      []
    | mod_caps ->
      (* [UseSingle]/[UseAll]/[UseExcept] file one entry at the decl's own span;
         [UseNames] files one per listed name, at that name's span. *)
      let spans = sp :: (match ud.Ast.use_sel with
        | Ast.UseNames names -> List.map (fun (n : Ast.name) -> n.Ast.span) names
        | Ast.UseAll | Ast.UseSingle | Ast.UseExcept _ -> []) in
      (match List.filter (fun ie -> List.mem ie.ie_span spans) !(env.import_tracker) with
       | [] -> mod_caps   (* no tracker entry to read demand from: as before *)
       | entries ->
         let used =
           List.concat_map
             (fun ie -> Hashtbl.fold (fun k () acc -> k :: acc) ie.ie_used_names [])
             entries
         in
         let view = Lazy.force trans_closures in
         let caps_of_name (n : string) : string list =
           (* A recorded name is either bare ("pure_double", rebound by
              `import M`) or fully dotted ("M.pure_double" / "Sub.pure_double",
              matched by the prefix index).  Closure keys are "Mod.fn" for a
              nested module and BARE for the entry module's own top-level
              functions, so try, in order: the imported module's own
              qualification of a bare name; the name verbatim; and — for
              `use A.B` re-exporting under the short "B.f" spelling — the
              imported path plus the name's tail. *)
           let candidates =
             (imported ^ "." ^ n) :: n ::
             (match String.index_opt n '.' with
              | Some i ->
                [ imported ^ "." ^ String.sub n (i + 1) (String.length n - i - 1) ]
              | None -> [])
           in
           match List.find_map (fun k -> closure_find view k) candidates with
           | Some caps -> caps
           | None -> mod_caps
         in
         let demanded = List.concat_map caps_of_name used in
         (* FILTER [mod_caps] rather than return [demanded] directly.  The
            result is a SUBSET of what this import required before, by
            construction — which is the whole safety property: this change may
            only ever require less, so nothing that compiles today can start
            failing.  Returning [demanded] itself would not have that property:
            a referenced function's closure can contain a capability the
            imported module never declared (Check 1b only WARNS about a
            capability builtin called directly in a body), and propagating that
            outward would be a brand-new error on code that compiles today.

            A declared cap is kept when some referenced function demands
            something related to it in either direction: [cap_subsumes c d] for
            an umbrella declaration ([needs IO] kept by a demanded IO.Console),
            [cap_subsumes d c] for the exact/narrower case. *)
         List.filter
           (fun c -> List.exists
               (fun d -> cap_subsumes c d || cap_subsumes d c) demanded)
           mod_caps)
  in
  let module_wide_caps : string list =
    (* Caps that apply to every function in this module regardless of which
       function's own signature/body/extern-block produced them: declared
       [needs] (in-scope for the whole module body) and caps propagated in
       from imported modules (Check 4). *)
    let propagated = List.concat_map (function
      | Ast.DUse (ud, sp) ->
        let imported = String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path) in
        import_required_caps ud sp imported
      | _ -> []
    ) decls in
    declared_needs @ propagated
  in
  let record_fn_caps (fn_qname : string) (own_caps : string list) =
    let prior = Option.value ~default:[] (Hashtbl.find_opt env.cap_closures fn_qname) in
    let merged = March_caps.Cap_lattice.normalize (module_wide_caps @ own_caps @ prior) in
    Hashtbl.replace env.cap_closures fn_qname merged;
    (* Parallel own-caps-only projection (Phase5C-C.5 design correction): same
       accumulate-across-call-sites behavior as [cap_closures] above, but
       WITHOUT folding in [module_wide_caps]. This is what the migrate_state
       IO-free check needs — the merged closure would falsely blame a pure
       migrate_state for its module's handler-level [needs]. *)
    let prior_own = Option.value ~default:[] (Hashtbl.find_opt env.own_cap_closures fn_qname) in
    let merged_own = March_caps.Cap_lattice.normalize (own_caps @ prior_own) in
    cap_tbl_replace env.own_cap_closures fn_qname merged_own
  in
  (* Body-only capability recording for the `--check`-side ceiling. [caps] must
     be the function's DIRECT body-builtin caps (never signature caps).
     Accumulates across a function's multiple recording sites like
     [record_fn_caps]. [sp] is the declaration's span: a stdlib-spanned
     function is marked TRANSPARENT, which serves two roles — its caps roll up
     to the user callers that reach them, AND it is excluded from the set of
     functions the ceiling holds against a module's [needs]. The latter is why
     the marking must be span-accurate down to individual PRELUDE functions
     (stdlib code unwrapped into the entry module, so bare-named): mistaking a
     prelude function for an entry-module one would attribute every capability
     the prelude touches to the entry module. Called for EVERY function
     (even cap-free ones) so transparency is marked regardless of body caps. *)
  let record_body_caps (fn_qname : string) (sp : Ast.span) (caps : string list) =
    (if caps <> [] then
       let prior = Option.value ~default:[] (Hashtbl.find_opt env.body_cap_closures fn_qname) in
       Hashtbl.replace env.body_cap_closures fn_qname
         (March_caps.Cap_lattice.normalize (caps @ prior)));
    if span_is_stdlib sp then Hashtbl.replace env.stdlib_fns fn_qname ()
  in
  (* A user's own top-level fn may share a bare name with a Prelude fn
     (Prelude is unwrapped into the entry module, so both key to the bare
     name).  The user's definition shadows the Prelude's for every call that
     resolves to it, and Prelude's own code never calls a shadowable name
     ([Prelude_collision] rejects the rest), so the two must not accumulate
     into one row: the user's replaces the Prelude's, and a later Prelude
     record of the same key is dropped.  Without this a file-reading user
     [map] made [println] need IO.FileRead, and the user fn was marked
     transparent to the ceiling (specs/progress/2026-11-21-cap-row-key-
     collides-with-prelude-fn.md). *)
  let entry_key_from_stdlib : (string, bool) Hashtbl.t = Hashtbl.create 16 in
  let claim_entry_key (key : string) (sp : Ast.span) : bool =
    if cap_qname_prefix <> "" then true
    else if span_is_stdlib sp then begin
      match Hashtbl.find_opt entry_key_from_stdlib key with
      | Some false -> false
      | _ -> Hashtbl.replace entry_key_from_stdlib key true; true
    end else begin
      (* The Prelude is usually checked in an earlier call, so its record is
         known here only by its [stdlib_fns] mark. *)
      if Hashtbl.mem env.stdlib_fns key
         || Hashtbl.find_opt entry_key_from_stdlib key = Some true then begin
        List.iter (fun t -> cap_tbl_remove t key)
          [ env.cap_closures; env.own_cap_closures; env.body_cap_closures ];
        Hashtbl.remove env.stdlib_fns key;
        cap_tbl_remove env.fn_refs key;
        Hashtbl.remove env.fn_row_bodies key
      end;
      Hashtbl.replace entry_key_from_stdlib key false;
      true
    end
  in
  (* Reference edges for the per-function TRANSITIVE capability closure
     ([fn_transitive_capability_closures]). Purely additive bookkeeping — no
     Check 1/1b/1c/2/3/4/5/6 diagnostic reads [env.fn_refs].

     [free_vars_expr] rather than [March_ast.Calls]: the call-walker collects
     only [EApp] callees, so a function passed as a VALUE — [apply(xs, noisy)]
     — would contribute no edge and its capabilities would silently vanish
     from the caller's closure. That is the fail-open direction. The
     free-variable walk collects every [EVar], bare and dotted, and respects
     shadowing, so an inner binding that happens to share a top-level
     function's name does not manufacture a spurious edge.

     Each body is paired with the names ITS OWN PARAMETERS bind, and those seed
     [free_vars_expr]'s [bound] list. This is load-bearing, not hygiene:
     [free_vars_expr] binds lambda / [let] / match-arm / [let?] binders
     internally, but it has no visibility into a clause's parameter list, so
     passing [] would let

       pfn helper(p) do file_read(p) end
       fn wrap(helper) do helper(1) end

     record an edge from [wrap] to the SIBLING [helper] — [wrap] would inherit
     [IO.FileRead] while being pure. That is a false positive, which this
     subsystem treats as its cardinal sin. (Note [dependency_order_dfn_run]'s
     [deps_of] does pass []; there an over-approximation only perturbs
     dependency ORDERING, which is harmless. Here it fabricates a capability.)

     Merged with any prior entry, matching [record_fn_caps]'s
     accumulate-across-call-sites behavior. *)
  let record_fn_refs (fn_qname : string) (bodies : (string list * Ast.expr) list) =
    let refs = List.concat_map (fun (bound, e) -> free_vars_expr bound e) bodies in
    (* A `spawn(Actor)` reaches the actor's message handlers at runtime, but
       neither the call walk nor [free_vars_expr] sees that edge — the actor
       name is a nullary [ECon] tag both walks discard.  Emit each spawned
       actor's bare name as an extra reference; the [DActor] arm registers the
       matching [Actor -> handler_qname] edges, so a handler's capabilities
       flow into the closure of every function that spawns its actor, and thus
       into [main]'s grant.  Charged on SPAWN (reachability), so a defined-but-
       never-spawned actor stays free like any other dead code. *)
    let spawn_refs =
      List.concat_map
        (fun (_, e) -> March_ast.Calls.spawned_actor_names [] e) bodies
    in
    let prior = Option.value ~default:[] (Hashtbl.find_opt env.fn_refs fn_qname) in
    cap_tbl_replace env.fn_refs fn_qname
      (List.sort_uniq compare (refs @ spawn_refs @ prior));
    (* R1 stage C (now removed, 2026-08-13 — see [check_fn_grants]'s deletion
       note near [fn_grant_points]): retain the same (params, body) pairs the
       reference walk used, so a row SEED can be derived from them later.
       Deliberately not walked here: the seed walk is a second full pass over
       every function body, and its output ([deps]/[unknown]) is read only by
       [dump_cap_rows]'s debug dump — nothing enforces on it anymore. Doing it
       eagerly cost ~18% of `--check` wall-clock across the conformance corpus
       for a result almost every program discards. Storing the pairs is
       O(1) — they are already-built AST nodes. *)
    let prior_bodies =
      Option.value ~default:[] (Hashtbl.find_opt env.fn_row_bodies fn_qname)
    in
    Hashtbl.replace env.fn_row_bodies fn_qname (prior_bodies @ bodies)
  in
  (* Names bound by a clause's parameter list. [FPPat] goes through
     [free_vars_pattern] so a destructuring head ([fn f((a, b))]) binds its
     components too, not just a bare [PatVar]. *)
  let fn_clause_param_names (c : Ast.fn_clause) : string list =
    List.concat_map (function
      | Ast.FPNamed p | Ast.FPDefault (p, _) -> [ p.Ast.param_name.txt ]
      | Ast.FPPat pat -> free_vars_pattern pat)
      c.Ast.fc_params
  in
  (* ── Coverage-gap closure, 2026-08-06 ────────────────────────────────
     [record_fn_caps]/[record_fn_refs] used to fire for [DFn]s, actor handlers
     and [DExtern]s only.  Module-level [DLet] bodies, interface default-method
     bodies, impl-method bodies and default-argument expressions got NO
     own(...) entry, so an edge pointing at one contributed nothing and the
     transitive closure of anything that REACHED one came back silently
     truncated — dropping a capability Check 4 required before demand-driven
     propagation landed (see
     specs/progress/2026-08-06-record-fn-caps-misses-dlet-and-methods.md).

     Unlike the [DFn] scan, none of this feeds the Check 1b/Check 2
     DIAGNOSTIC lists ([body_cap_uses] / [used_caps]): it only populates the
     closure tables.  Keeping the diagnostic surface byte-identical is
     deliberate — this change exists to restore ENFORCEMENT that the closure
     lost, not to start warning about forms that never warned. *)
  let builtin_caps_of_expr ?(bound = []) (e : Ast.expr) : string list =
    List.filter_map
      (fun (call_name, _) -> cap_of_builtin_call call_name)
      (March_ast.Calls.builtin_candidate_calls ~bound e)
  in
  (* ocap phase 4 (Task 8): a call of a gated builtin's stdlib entry point
     (`File.write`, [entry_cap_table]) is charged to the CLOSURE of the code
     that makes it, as the builtin was, now that user code can call only the
     entry point.  Without it the closures held nothing for such code
     (signature caps aside), so `march caps`, the hot-reload manifest's
     per-function `caps=` and the --cap-sandbox profile under-reported it.
     The diagnostic body scan ([body_cap_uses], [record_body_caps]) is left
     as it was, but the closures feed [cap_grant_exceeded], whose chain now
     ends at the function that calls the entry point (`main -> slurp`, no
     longer `main -> slurp -> File.read`; see
     specs/todos/2026-11-17-ocap-merged-needs-report-at-entry-points.md). *)
  let entry_caps_of_expr ?(bound = []) (e : Ast.expr) : string list =
    List.filter_map
      (fun (call_name, _) -> List.assoc_opt call_name entry_cap_table)
      (March_ast.Calls.builtin_candidate_calls ~bound e)
  in
  let default_param_exprs (c : Ast.fn_clause) : Ast.expr list =
    List.filter_map (function Ast.FPDefault (_, e) -> Some e | _ -> None)
      c.Ast.fc_params
  in
  (* ocap phase 5 (decision 6): a literal `restrict` block is its own owner.
     Its reach is its own operations, its direct calls' rows and the lambdas
     made in it (charged to the block, as a lambda is charged to the function
     that makes it), and [Typecheck.check_fn_bounds] holds that reach under
     the block's kinds.  The block's own record lives in [restrict_owners],
     never in the closure tables: the enclosing function's row already holds
     the block (its body is part of the function's), so nothing about the
     function changes.  [bound] is the owner's parameters; the walk adds every
     binder in scope at the block, exactly as [free_vars_expr] scopes them, so
     a local that shadows a top-level function is not a call of it.  The
     entries were validated where they were typed (a scope expression is
     checked by [infer_expr], restrict or not); an unknown capability bounds
     nothing.  A computed restrict is checked at run time only. *)
  let record_restricts ~(owner : string) (bodies : (string list * Ast.expr) list) : unit =
    let record scope (entries : (Ast.name list * string option) list) body (sp : Ast.span) =
      let key = Printf.sprintf "%s$restrict@%d:%d" owner sp.Ast.start_line sp.Ast.start_col in
      let kw =
        { sp with Ast.end_line = sp.Ast.start_line;
                  end_col = sp.Ast.start_col + String.length "restrict" }
      in
      let kinds =
        List.sort_uniq String.compare
          (List.filter_map
             (fun (p, _) ->
                let c = cap_path_of_names p in
                if March_caps.Cap_lattice.suggest_cap c = None then Some c else None)
             entries)
      in
      let ops =
        List.filter_map
          (fun (n, csp) ->
             match cap_of_builtin_call n with
             | Some c -> Some (c, n, csp)
             | None ->
               Option.map (fun c -> (c, n, csp)) (List.assoc_opt n entry_cap_table))
          (List.rev (March_ast.Calls.builtin_candidate_calls ~bound:scope body))
      in
      (* Each reference is reported where it is written.  The sites come
         from a walk with [free_vars_expr]'s scoping: looking a name up in
         the unscoped call list put the caret on a call of a LOCAL `fn go`
         when the block later called the top-level `go`, and a function used
         as a value had no site at all (it was reported at the keyword). *)
      let sites = free_var_sites scope body in
      let spawned = March_ast.Calls.spawned_actor_names [] body in
      let refs = List.sort_uniq String.compare (free_vars_expr scope body @ spawned) in
      let ro_refs =
        List.map
          (fun r ->
             let mine = List.filter (fun (n, _, _) -> n = r) sites in
             match List.find_opt (fun (_, _, call) -> call) mine, mine with
             | Some (_, nsp, _), _ -> (r, nsp, Ref_call)
             | None, _ when List.mem r spawned -> (r, kw, Ref_spawn)
             | None, (_, nsp, _) :: _ -> (r, nsp, Ref_value)
             | None, [] -> (r, kw, Ref_value))
          refs
      in
      Hashtbl.replace env.restrict_owners key { ro_owner = owner; ro_ops = ops; ro_refs };
      Hashtbl.replace env.fn_bound_points key
        { fb_caps = kinds; fb_span = kw; fb_site = kw;
          fb_origin =
            Restrict_block (Filename.basename sp.Ast.file ^ ":" ^ string_of_int sp.Ast.start_line) }
    in
    let rec go scope (e : Ast.expr) : unit =
      let go' = go scope in
      match e with
      | Ast.ERestrict (es, b, sp) ->
        (match March_caps.Scope_expr.restrict_entries es with
         | Some entries -> record scope entries b sp
         | None -> ());
        List.iter go' es;
        go' b
      | Ast.EMock (es, h, b, _) -> List.iter go' es; go' h; go' b
      | Ast.ELam (ps, body, _) ->
        go (List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) ps @ scope) body
      | Ast.EBlock (es, _) -> block scope es
      | Ast.ELet (b, _) -> go' b.Ast.bind_expr
      | Ast.EMatch (scrut, branches, _) ->
        go' scrut;
        List.iter
          (fun (br : Ast.branch) ->
             let inner = free_vars_pattern br.Ast.branch_pat @ scope in
             Option.iter (go inner) br.Ast.branch_guard;
             go inner br.Ast.branch_body)
          branches
      | Ast.ELetFn (name, ps, _, body, _) ->
        go ((name.Ast.txt :: List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) ps)
            @ scope) body
      | Ast.ELetQ (p, result, cont, _) | Ast.ELetStar (p, result, cont, _) ->
        go' result;
        go (free_vars_pattern p @ scope) cont
      | Ast.EApp (f, args, _) -> go' f; List.iter go' args
      | Ast.ECon (_, args, _) | Ast.ETuple (args, _) | Ast.EAtom (_, args, _) ->
        List.iter go' args
      | Ast.ERecord (fields, _) -> List.iter (fun (_, x) -> go' x) fields
      | Ast.ERecordUpdate (base, fields, _) ->
        go' base; List.iter (fun (_, x) -> go' x) fields
      | Ast.EIf (c, t, f, _) -> go' c; go' t; go' f
      | Ast.ECond (arms, _) -> List.iter (fun (c, b) -> go' c; go' b) arms
      | Ast.EPipe (a, b, _) | Ast.ESend (a, b, _) -> go' a; go' b
      | Ast.EField (x, _, _) | Ast.EAnnot (x, _, _) | Ast.ESpawn (x, _)
      | Ast.EAssert (x, _) | Ast.ESigil (_, x, _) | Ast.ERefineMsg (x, _, _)
      | Ast.EDbg (Some x, _) -> go' x
      | Ast.EProof (p, _) -> List.iter go' (Ast.proof_children p)
      | Ast.EVar _ | Ast.ELit _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> ()
    and block scope = function
      | [] -> ()
      | Ast.ELet (b, _) :: rest ->
        go scope b.Ast.bind_expr;
        block (free_vars_pattern b.Ast.bind_pat @ scope) rest
      | (Ast.ELetFn (name, _, _, _, _) as e) :: rest ->
        (* As in [free_vars_block]: a local fn is in scope for the rest of
           its block.  One made before a restrict and called in it is a
           function value brought in (design §5), not a direct call. *)
        go scope e;
        block (name.Ast.txt :: scope) rest
      | e :: rest -> go scope e; block scope rest
    in
    (* Most bodies hold no restrict at all (the whole stdlib, and every
       program written before phase 5), so test for one first without the
       scope bookkeeping: the walk below allocates a scope list per binder
       (final review F8). *)
    let rec has (e : Ast.expr) : bool =
      match e with
      | Ast.ERestrict _ | Ast.EMock _ -> true
      | Ast.EVar _ | Ast.ELit _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> false
      | Ast.ELam (_, x, _) | Ast.ELetFn (_, _, _, x, _) | Ast.EField (x, _, _)
      | Ast.EAnnot (x, _, _) | Ast.ESpawn (x, _) | Ast.EAssert (x, _) | Ast.ESigil (_, x, _)
      | Ast.ERefineMsg (x, _, _) | Ast.EDbg (Some x, _) -> has x
      | Ast.ELet (b, _) -> has b.Ast.bind_expr
      | Ast.EBlock (es, _) | Ast.ECon (_, es, _) | Ast.ETuple (es, _) | Ast.EAtom (_, es, _) ->
        List.exists has es
      | Ast.EMatch (scrut, branches, _) ->
        has scrut
        || List.exists
             (fun (br : Ast.branch) ->
                Option.fold ~none:false ~some:has br.Ast.branch_guard || has br.Ast.branch_body)
             branches
      | Ast.ELetQ (_, a, b, _) | Ast.ELetStar (_, a, b, _) | Ast.EPipe (a, b, _)
      | Ast.ESend (a, b, _) -> has a || has b
      | Ast.EApp (f, args, _) -> has f || List.exists has args
      | Ast.ERecord (fields, _) -> List.exists (fun (_, x) -> has x) fields
      | Ast.ERecordUpdate (base, fields, _) -> has base || List.exists (fun (_, x) -> has x) fields
      | Ast.EIf (c, t, f, _) -> has c || has t || has f
      | Ast.ECond (arms, _) -> List.exists (fun (c, b) -> has c || has b) arms
      | Ast.EProof (p, _) -> List.exists has (Ast.proof_children p)
    in
    List.iter (fun (bound, e) -> if has e then go bound e) bodies
  in
  (* Record one non-[DFn] expression owner: its own builtin-implied caps and
     its reference edges, with [bound] seeding [free_vars_expr] exactly the way
     [record_fn_refs] does for a clause's parameters. *)
  let record_expr_owner ?(sp = Ast.dummy_span) (qname : string) (bound : string list)
      (es : Ast.expr list) =
    let body_caps = List.concat_map (builtin_caps_of_expr ~bound) es in
    record_fn_caps qname (body_caps @ List.concat_map (entry_caps_of_expr ~bound) es);
    record_body_caps qname sp body_caps;
    record_fn_refs qname (List.map (fun e -> (bound, e)) es);
    record_restricts ~owner:qname (List.map (fun e -> (bound, e)) es)
  in
  (* Append a single reference edge without a body walk. Used only for the
     impl dispatch node, which owns no expression of its own. *)
  let record_dispatch_edge (dispatch_qname : string) (target : string) =
    let prior =
      Option.value ~default:[] (Hashtbl.find_opt env.fn_refs dispatch_qname)
    in
    cap_tbl_replace env.fn_refs dispatch_qname
      (List.sort_uniq compare (target :: prior))
  in
  (* Desugar's [expand_defaults_decl] rewrites [fn f(x \\ d)] into arity-
     mangled [f$0]/[f$1] declarations with [d] moved into [f$0]'s BODY, and it
     runs before the typechecker (bin/main.ml, and [parse_and_desugar] in the
     tests).  It does NOT rewrite call sites — those still say [f] — and it
     emits no dispatcher [DFn], so the base name had no closure entry at all
     and every caller's closure was truncated.  Recording each variant's caps
     and edges under the base name too is what makes a reference to [f]
     resolve.  A user cannot write ['$'] in an identifier, so this can only
     ever fire on a desugar-generated name. *)
  let arity_mangled_base (n : string) : string option =
    match String.rindex_opt n '$' with
    | None -> None
    | Some i ->
      let suffix = String.sub n (i + 1) (String.length n - i - 1) in
      if i > 0 && suffix <> ""
         && String.for_all (fun c -> c >= '0' && c <= '9') suffix
      then Some (String.sub n 0 i)
      else None
  in
  (* [DFn]s declared directly in this module — the guard that keeps the
     interface-default and impl DISPATCH nodes below from ever claiming a
     plain function's key.

     A defaulted [fn f(x \\ d)] reaches here only as its arity-mangled
     variants ([f$1]/[f$2]), with no base [DFn] named [f] — yet the [DFn] arm
     further down records every variant's caps and edges under the bare [f]
     too (via [arity_mangled_base] above).  So "this module declares a [fn]
     called [f]" has to count the mangled variants, or the guard misses them
     and the dispatch edge lands on the very key the real function's callers
     resolve through: a pure defaulted [f] then inherits the method's
     capabilities in the transitive closure (measured 2026-09-22: bare
     [greet_loud] closed over [IO.Console]).  Both sites now agree on what
     declaring [f] means.  Pinned by
     [test_interface_default_does_not_capture_a_defaulted_fn]. *)
  let module_fn_names =
    List.concat_map (function
        | Ast.DFn (def, _) ->
          let n = def.Ast.fn_name.Ast.txt in
          n :: Option.to_list (arity_mangled_base n)
        | _ -> [])
      decls
  in
  List.iter (fun (d : Ast.decl) ->
      match d with
      (* A module-level binding is an ordinary value name: key it exactly the
         way a [DFn] of that name would be keyed, so a reference to it
         resolves.  A destructuring binding attributes the body to EVERY name
         it binds — any of them can be the route a caller takes. *)
      | Ast.DLet (_, b, dsp) ->
        List.iter
          (fun n ->
             let q = cap_qname n in
             (* Only the ENTRY module's top-level [let]s are always-run: lower.ml
                splices those into `main`'s body, so DCE keeps them
                unconditionally. A NESTED module's [let] lowers to an ordinary
                zero-arg function DCE prunes when unreachable — rooting it here
                would over-report a dead nested [let] `--compile` accepts. Gate
                on the empty prefix, which is exactly the entry module. *)
             if cap_qname_prefix = "" then
               Hashtbl.replace env.ceiling_extra_roots q ();
             (* A granted package's module-level binding is in its grant's
                reach whether or not anything references it. *)
             Option.iter (fun p ->
                 let key = p ^ "$grant" in
                 let go =
                   match Hashtbl.find_opt env.grant_owners key with
                   | Some go -> go
                   | None ->
                     let go = { go_pkg = p; go_refs = []; go_ops = [] } in
                     Hashtbl.replace env.grant_owners key go;
                     go
                 in
                 go.go_ops <- go.go_ops @ [ (q, dsp) ])
               grant_pkg;
             record_expr_owner ~sp:dsp q [] [ b.Ast.bind_expr ])
          (match free_vars_pattern b.Ast.bind_pat with
           | [] ->
             (* `let _ = e` (or `let () = e`) binds no name, but [e] still
                runs at module start: key it by a name no source can write
                (`let@<line>`), or nothing roots it and a granted package's
                `let _ = B.f()` escaped the dependency-grant check. *)
             [ Printf.sprintf "let@%d" dsp.Ast.start_line ]
           | names -> names)
      (* An interface DEFAULT body is keyed by a mangled name for exactly the
         reason an impl method is, and the bare name is only a dispatch edge.

         The first version of this change wrote the default body's caps
         DIRECTLY onto [cap_qname md_name] with no mangling and no guard, on
         the assumption that a module could not declare both an interface
         method and a plain [fn] of that name.  That assumption is false —

           mod Inner do
             interface Greeter(a) do
               fn greet : a -> Unit
               fn greet_loud : a -> Unit do fn (x) -> print("loud") end
             end
             fn greet_loud(n : Int) : Int do n + 1 end
           end

         typechecks with exit 0, and [record_fn_caps] MERGES, so the pure
         [greet_loud] silently absorbed [IO.Console].  That is a false
         positive, and it was observable on the hot-deploy manifest, which
         reads [fn_own_capability_closures] unfiltered — no Check-4
         [mod_caps] filter stands between it and a deploy capability gate.
         Pinned by [test_interface_default_does_not_capture_a_same_named_fn]. *)
      | Ast.DInterface (idef, idsp) ->
        List.iter (fun (m : Ast.method_decl) ->
            (match m.Ast.md_needs with
             | Some (paths, nsp) ->
               List.iter (fun p -> ignore (unknown_bound_cap ~span:nsp (cap_path_of_names p))) paths
             | None -> ());
            match m.Ast.md_default with
            | None -> ()
            | Some e ->
              let mangled =
                cap_qname
                  (idef.Ast.iface_name.Ast.txt ^ "$default." ^ m.Ast.md_name.Ast.txt)
              in
              cap_tbl_replace env.fn_scopes mangled cap_qname_prefix;
              record_expr_owner ~sp:idsp mangled [] [ e ];
              record_iface_bound ~qname:mangled ~iface:idef.Ast.iface_name.Ast.txt
                ~impl_ty:None ~site:m.Ast.md_name.Ast.span m;
              if not (List.mem m.Ast.md_name.Ast.txt module_fn_names) then
                record_dispatch_edge (cap_qname m.Ast.md_name.Ast.txt) mangled)
          idef.Ast.iface_methods
      (* An impl method is keyed by TIR's [Iface$Ty.method] mangling.  This is
         collision-free in both directions that matter: an ordinary qualified
         name never contains ['$'] (see [Tir_names.is_iface_mangled]), so a
         [DFn] of the same short name can never share the key and have its
         capabilities silently merged; and two impls of the same method for
         DIFFERENT types get distinct keys, so a caller cannot inherit a
         sibling impl's capabilities.

         A reference site says the BARE method name, though, so the mangled key
         alone would leave every caller truncated.  The bare name therefore
         becomes a DISPATCH node whose only content is an edge to each impl —
         the union over impls, which is the sound reading of a name whose
         target is chosen by type.  It is emitted only when this module
         declares no [DFn] of that name, so the dispatch node can never absorb
         a plain function's identity. *)
      | Ast.DImpl (idef, idsp) ->
        let ty_key = impl_ty_key idef.Ast.impl_ty in
        let iface_def = find_interface idef.Ast.impl_iface.Ast.txt in
        List.iter (fun ((mn : Ast.name), (def : Ast.fn_def)) ->
            let mangled =
              cap_qname
                (idef.Ast.impl_iface.Ast.txt ^ "$" ^ ty_key ^ "." ^ mn.Ast.txt)
            in
            cap_tbl_replace env.fn_scopes mangled cap_qname_prefix;
            List.iter (fun (c : Ast.fn_clause) ->
                record_expr_owner ~sp:idsp mangled (fn_clause_param_names c)
                  (c.Ast.fc_body :: Option.to_list c.Ast.fc_guard
                   @ default_param_exprs c))
              def.Ast.fn_clauses;
            let iface_method =
              Option.bind iface_def (fun (iface : Ast.interface_def) ->
                  Option.map
                    (fun m -> (iface.Ast.iface_name.Ast.txt, m))
                    (List.find_opt
                       (fun (m : Ast.method_decl) -> m.Ast.md_name.Ast.txt = mn.Ast.txt)
                       iface.Ast.iface_methods))
            in
            let own_origin =
              Impl_method
                { iface =
                    (match iface_method with
                     | Some (iface, _) -> iface
                     | None -> idef.Ast.impl_iface.Ast.txt);
                  impl_ty = ty_key }
            in
            (match def.Ast.fn_needs, iface_method with
             | None, Some (iface, m) ->
               record_iface_bound ~qname:mangled ~iface ~impl_ty:(Some ty_key) ~site:mn.Ast.span m
             | Some (paths, nsp), Some (iface, m) ->
               (* An impl may narrow its interface's bound, never widen it.
                  Within it, the impl's own (tighter) bound is the one held;
                  past it, the interface's is, so the body is still checked
                  against the bound that actually applies. *)
               (match iface_method_bound m with
                | None -> record_fn_bound ~origin:own_origin ~qname:mangled def
                | Some (ibound, _) ->
                  let own = List.sort_uniq String.compare (List.map (fun (p, _) -> cap_path_of_names p) paths) in
                  let wider =
                    List.filter (fun c -> not (List.exists (fun b -> cap_subsumes b c) ibound)) own
                  in
                  if wider = [] then record_fn_bound ~origin:own_origin ~qname:mangled def
                  else begin
                    let show_b b = if b = [] then "()" else String.concat ", " b in
                    Err.error ~code:Err.Code.cap_bound_iface env.errors ~span:nsp
                      (Printf.sprintf
                         "`%s` in `impl %s(%s)` declares `needs %s`, which is wider than \
                          interface `%s`'s `needs %s` for `%s`.\n\
                          help: narrow the impl's bound to within the interface's."
                         mn.Ast.txt iface ty_key (show_b own) iface (show_b ibound) mn.Ast.txt);
                    record_iface_bound ~qname:mangled ~iface ~impl_ty:(Some ty_key) ~site:mn.Ast.span m
                  end)
             | _ -> record_fn_bound ~origin:own_origin ~qname:mangled def);
            if not (List.mem mn.Ast.txt module_fn_names) then
              record_dispatch_edge (cap_qname mn.Ast.txt) mangled)
          idef.Ast.impl_methods
      | _ -> ())
    decls;
  (* The middle component is the enclosing function's bare name when the use
     comes from a single named function ([DFn]/[DImpl] method/[DActor]
     handler), and [""] otherwise (a type decl, extern block, or interface
     signature names no single function). [""] can never equal ["main"], so
     Check 3 below can compare against it safely to exempt `main`'s own
     Cap(IO) parameter without affecting any non-function-scoped use. *)
  let used_caps : (string * string * Ast.span) list = List.concat_map (function
    | Ast.DFn (def, sp) ->
      let param_tys = List.filter_map (fun p ->
        match p with
        | Ast.FPNamed { param_ty = Some t; _ } -> Some t
        | _ -> None
      ) (List.concat_map (fun c -> c.Ast.fc_params) def.fn_clauses) in
      let ret_tys = Option.to_list def.fn_ret_ty in
      let sig_caps = List.concat_map cap_paths_in_surface_ty (param_tys @ ret_tys) in
      let qname = cap_qname def.fn_name.txt in
      (match Ast.scoped_params_of_attrs def.fn_attrs with
       | [] -> ()
       | is -> Hashtbl.replace env.scoped_params qname is);
      if claim_entry_key qname sp then record_fn_caps qname sig_caps;
      (* Record which functions carry a concrete [Cap(P)] PARAMETER.  R1 stage
         C once made this a discharge point, checked once at the end of
         [check_module_core] by [check_fn_grants]; that check was REMOVED
         2026-08-13 (see [fn_grant_points]'s doc comment) because it made a
         capability parameter a per-function ceiling, forcing threading.  This
         recording step stays — Task 8 reads [fn_grant_points] — but nothing
         currently checks it.

         Parameters only, not [ret_tys]: returning a [Cap(X)] is minting or
         forwarding one, not being handed one to spend.

         [main] is skipped — [check_main_grant] is its discharge point.
         [Cap(a)] contributes nothing: [caps_in_ty] yields no path for a type
         VARIABLE, so capability-polymorphic plumbing creates no gate. *)
      let param_caps = List.concat_map cap_paths_in_surface_ty param_tys in
      if param_caps <> [] && def.fn_name.txt <> "main" then
        Hashtbl.replace env.fn_grant_points qname
          (List.sort_uniq String.compare param_caps, sp);
      record_fn_bound ~qname def;
      (* Annotations INSIDE the body are uses too, and were invisible here
         until 2026-08-05 — see [cap_annots_in_expr].

         Deliberately NOT passed to [record_fn_caps]: signature caps propagate
         to callers because they are the function's interface, while a local
         annotation is not, and folding it into the propagated closure would
         widen every caller's ceiling on the strength of a binding they cannot
         see.  So a body annotation is reported against this module's [needs]
         and stops there. *)
      let body_annot_caps =
        List.concat_map (fun (c : Ast.fn_clause) -> cap_annots_in_expr [] c.Ast.fc_body)
          def.fn_clauses
      in
      List.map (fun cap -> (cap, def.fn_name.txt, sp)) sig_caps
      @ List.map (fun (c, s) -> (c, def.fn_name.txt, s)) body_annot_caps
    (* H9 gap fix: also check actor handler signatures for Cap usage.
       Actor handlers can receive Cap(X) values as message arguments; those
       must also be covered by module-level [needs] declarations. *)
    | Ast.DActor (_, name, actor, sp) ->
      (* Record each handler's own per-function cap closure under a
         MODULE-QUALIFIED key ("Sub.Weeble_Zorp"), exactly like a sibling
         [DFn].

         The C1 fix (2026-08-06) originally keyed these BARE, to match the
         name TIR gives the synthesized handler function (lib/tir/
         lower_actor.ml's [lower_handler]: [fn_name = name ^ "_" ^
         h.ah_msg.txt], with [name] the actor's own bare name — a handler on
         actor [Weeble] nested inside [App.Sub] still lowers to bare
         [Weeble_Zorp]).  But TIR does NOT disambiguate that name across
         modules either: it records ownership out-of-band instead
         ([March_tir.Handler_owner], registered from lower.ml's nested-[DActor]
         arm).  Keying the cap closure bare therefore made two same-named
         actors in different modules share ONE key, and [record_fn_caps]
         UNIONs — so spawning either actor charged the merged capabilities of
         BOTH (specs/todos/2026-08-16-actor-grant-same-name-false-positive.md:
         sound, but a false positive that rejects valid code with a chain
         pointing at the wrong actor).

         Qualifying the key is safe because every consumer of the closure
         tables resolves a bare reference against the referring key's module
         prefix FIRST ([Cap_rows.solve]'s [resolve], [cap_reach_chain]'s
         two-way push): a `spawn(Weeble)` inside `Sub` resolves to
         `Sub.Weeble`.  The one consumer that must see the BARE TIR spelling
         is the HCR manifest (bin/main.ml), which now bridges the two through
         [Handler_owner] — the same ownership channel TIR already keeps.  A
         bare ALIAS node is registered below so a bare spawn from OUTSIDE the
         declaring module still resolves.

         The signature-cap diagnostics above and the body-scanned caps below
         still merge in [module_wide_caps] via [record_fn_caps] the same way
         [DFn] does. *)
      let actor_qname = cap_qname name.txt in
      List.iter (fun (h : Ast.actor_handler) ->
          let fn_qname = actor_qname ^ "_" ^ h.ah_msg.txt in
          let body_caps = List.filter_map (fun (call_name, _) ->
              cap_of_builtin_call call_name
            ) (March_ast.Calls.builtin_candidate_calls
                 ~bound:(List.map (fun (p : Ast.param) -> p.param_name.txt) h.Ast.ah_params)
                 h.Ast.ah_body) in
          let hbound = List.map (fun (p : Ast.param) -> p.param_name.txt) h.Ast.ah_params in
          record_fn_caps fn_qname (body_caps @ entry_caps_of_expr ~bound:hbound h.Ast.ah_body);
          record_body_caps fn_qname sp body_caps;
          record_fn_refs fn_qname
            [ (List.map (fun (p : Ast.param) -> p.param_name.txt) h.Ast.ah_params,
               h.Ast.ah_body) ];
          record_restricts ~owner:fn_qname
            [ (List.map (fun (p : Ast.param) -> p.param_name.txt) h.Ast.ah_params,
               h.Ast.ah_body) ]
        ) (Ast.actor_body_handlers actor);
      (* Bridge the actor-NAME node to its handler functions, so a `spawn(A)`
         site — which [record_fn_refs] records as a reference to the name as
         WRITTEN (see its [spawn_refs]) — reaches [A]'s handlers in the closure
         walk.  Keyed module-qualified, matching the handler qnames above:
         a bare `spawn(A)` written inside A's own module resolves to
         [actor_qname] through the referring key's prefix. *)
      let handler_qnames =
        List.map (fun (h : Ast.actor_handler) -> actor_qname ^ "_" ^ h.Ast.ah_msg.txt)
          (Ast.actor_body_handlers actor)
      in
      (* The `init { ... }` initializer runs at spawn time, so its transitive
         IO is reachable exactly when a handler's is.  Fold its own builtin
         caps and its reference/spawn edges into the actor-NAME node too, so
         `main -> A` charges init alongside the handlers.  Without this an
         `init` that calls a file-writing helper escaped the grant entirely
         (the handler bridge alone did not cover it). *)
      let init_exprs = actor.Ast.actor_init :: child_init_args actor in
      let init_bound =
        List.map (fun (p : Ast.param) -> p.Ast.param_name.txt) actor.Ast.actor_init_params
      in
      let init_caps =
        List.concat_map (fun e ->
            List.filter_map (fun (call_name, _) -> cap_of_builtin_call call_name)
              (March_ast.Calls.builtin_candidate_calls ~bound:init_bound e)) init_exprs
      in
      record_fn_caps actor_qname init_caps;
      let prior_actor_refs =
        Option.value ~default:[] (Hashtbl.find_opt env.fn_refs actor_qname)
      in
      let init_refs = List.concat_map (free_vars_expr init_bound) init_exprs in
      let init_spawn_refs =
        List.fold_left March_ast.Calls.spawned_actor_names [] init_exprs
      in
      cap_tbl_replace env.fn_refs actor_qname
        (List.sort_uniq compare
           (handler_qnames @ init_refs @ init_spawn_refs @ prior_actor_refs));
      (* Bare ALIAS node, for a nested actor spawned by its BARE name from
         outside its declaring module (`use Sub` then `spawn(Weeble)` at the
         entry level): there the referring key has no module prefix, so
         [Cap_rows.solve]'s [resolve] falls through to the raw name and would
         find nothing — dropping the handler edge entirely, which is the
         FAIL-OPEN direction.  The alias carries no caps of its own; it only
         forwards to the qualified actor node.  When two modules declare the
         same actor name the alias forwards to BOTH, which restores the old
         union — but only for this genuinely ambiguous bare-spawn shape, not
         for the resolvable one the bug was about. *)
      if actor_qname <> name.txt then begin
        record_fn_caps name.txt [];
        let prior_alias =
          Option.value ~default:[] (Hashtbl.find_opt env.fn_refs name.txt)
        in
        cap_tbl_replace env.fn_refs name.txt
          (List.sort_uniq compare (actor_qname :: prior_alias))
      end;
      List.concat_map (fun (h : Ast.actor_handler) ->
          let param_tys = List.filter_map (fun (p : Ast.param) -> p.param_ty) h.ah_params in
          List.concat_map (fun t ->
            List.map (fun cap -> (cap, "", sp)) (cap_paths_in_surface_ty t)
          ) param_tys
        ) actor.actor_handlers
    (* An extern block declares `extern "lib" : Cap(X)` — that Cap(X) is a use
       of the capability, so a module with `needs X` + an extern block must not
       trigger the "declared but not used" warning. *)
    | Ast.DExtern (edef, sp) ->
      List.map (fun cap -> (cap, "", sp)) (cap_paths_in_surface_ty edef.ext_cap_ty)

    (* A capability named in a TYPE DECLARATION — a record field, a variant
       constructor argument, or an alias right-hand side — is a use of that
       capability.  Declaring the field does not let the module OBTAIN the
       capability, but it lets it hold one and pass one, which is exactly what
       the ceiling exists to make visible, and it is already how the identical
       capability is treated in a function signature.

       These arms were covered by the `| _ -> []` wildcard that used to end
       this match, so `type Handle = { tok : Cap(IO.FileWrite) }` under
       `needs IO.Console` typechecked clean with `--cap-strict`.  See
       reject/t148-t150. *)
    | Ast.DType (_, _, _, td, sp)
    | Ast.DAlwaysLinearType (_, _, _, _, td, sp) ->
      List.map (fun cap -> (cap, "", sp)) (March_caps.Cap_surface_ty.caps_in_type_def td)

    (* ── Everything below names no capability position ──────────────────
       Enumerated rather than wildcarded, deliberately.  Five separate bugs in
       this codebase have come from a capability walk ending in `| _ -> ()`
       that was inert until a declaration form grew a type position; the point
       of naming every constructor is that adding a 25th one breaks this build
       instead of silently opening a hole.  Do NOT collapse these back into a
       wildcard. *)
    | Ast.DMod _ ->
      (* Nested modules are checked by their own [check_module_needs] pass,
         which attributes diagnostics to the INNER module — verified: a `Cap`
         in a nested module's signature reports against the inner name.
         Recursing here would double-report against the outer module and
         against the wrong `needs`. *)
      []
    | Ast.DLet _ ->
      (* A top-level binding's annotation is a type position, but the value
         restriction means a top-level cap binding cannot be produced without
         a call whose signature is already walked above. Left uncovered
         deliberately; revisit if a witness appears. *)
      []
    (* An INTERFACE method signature is a signature, and Check 1 treats every
       other signature — plain [fn], actor handler, [extern] — as a use.  A
       default method body is a body, and its annotations are uses too.

       These were enumerated under "names no capability position" when this
       match was made exhaustive on 2026-08-05.  That was an explicit decision
       and it was wrong; found by the R8 audit (reject/t156).  The enumeration
       is why it was a reviewable mistake rather than a silent hole. *)
    | Ast.DInterface (idef, sp) ->
      let sig_caps =
        List.concat_map (fun (md : Ast.method_decl) -> cap_paths_in_surface_ty md.md_ty)
          idef.iface_methods
      in
      let body_caps =
        List.concat_map (fun (md : Ast.method_decl) ->
            match md.md_default with
            | None -> []
            | Some body -> cap_annots_in_expr [] body)
          idef.iface_methods
      in
      List.map (fun cap -> (cap, "", sp)) sig_caps
      @ List.map (fun (c, s) -> (c, "", s)) body_caps

    (* An IMPL method is a function: its signature and its body annotations are
       uses, exactly as a top-level [DFn]'s are.  Measured before this arm
       existed: the IDENTICAL annotation errored in a plain [fn] body and
       produced NOTHING in an [impl] method body — impl bodies were darker than
       ordinary functions, which is backwards, since an [impl] is where a
       dependency's capability use is least visible to a reader
       (reject/t157). *)
    | Ast.DImpl (idef, sp) ->
      let of_fn (fd : Ast.fn_def) =
        let param_tys =
          List.filter_map (function
              | Ast.FPNamed { param_ty = Some t; _ } -> Some t
              | _ -> None)
            (List.concat_map (fun c -> c.Ast.fc_params) fd.fn_clauses)
        in
        let sig_caps =
          List.concat_map cap_paths_in_surface_ty (param_tys @ Option.to_list fd.fn_ret_ty)
        in
        let body_caps =
          List.concat_map (fun (c : Ast.fn_clause) -> cap_annots_in_expr [] c.Ast.fc_body)
            fd.fn_clauses
        in
        List.map (fun cap -> (cap, fd.fn_name.txt, sp)) sig_caps
        @ List.map (fun (c, s) -> (c, fd.fn_name.txt, s)) body_caps
      in
      (* [impl_ty] itself can name a capability: `impl Grantor(Cap(IO))`. *)
      List.map (fun cap -> (cap, "", sp)) (cap_paths_in_surface_ty idef.impl_ty)
      @ List.concat_map (fun (_, fd) -> of_fn fd) idef.impl_methods

    | Ast.DProtocol _ | Ast.DSig _
    | Ast.DUse _ | Ast.DAlias _ | Ast.DNeeds _ | Ast.DProofCap _
    | Ast.DOpts _ | Ast.DTransitions _ | Ast.DApp _ | Ast.DDeriving _
    | Ast.DSatisfy _ | Ast.DTest _ | Ast.DDescribe _ | Ast.DSetup _
    | Ast.DSetupAll _ -> []
  ) decls in
  (* Body-scan: collect builtin calls that imply a cap need.
     Deduplicated to one warning per cap (first call-site span). *)
  (* ── Path-scope violations ──────────────────────────────────────────
     A literal path outside every scope declared for its capability is a
     DEFINITE violation and an error.  Three conditions keep this quiet
     otherwise, each deliberate:
       - no declaration for the capability at all -> silent; the existing
         needs checks already cover an undeclared capability, and reporting
         it twice would be noise;
       - at least one UNSCOPED declaration -> silent; unscoped means any path,
         so nothing is out of scope;
       - a computed path -> not collected at all, so nothing to say (it is
         checked at run time: March_desugar.Desugar_mod_scope).
     The scopes are the module's OWN declarations ([declared_scopes_of
     decls]), not [env.mod_need_scopes], which for a nested module holds the
     enclosing module's (specs/progress/2026-11-10-nested-path-scope-
     unchecked.md); a nested module declares its own `needs` (cap_ceiling).
     Every body of the module's own code is read ([module_own_exprs]: fns,
     lets, actors, impl methods, tests), the code the run-time check
     rewrites. *)
  let own_scopes = declared_scopes_of decls in
  List.iter (fun body ->
          List.iter (fun (builtin, path, sp) ->
              match cap_of_builtin_call builtin with
              | None -> ()
              | Some cap ->
                (* Scopes declared for this capability, or for anything that
                   subsumes it: needs IO.FileSystem("/srv") also scopes
                   IO.FileRead. *)
                let relevant =
                  List.filter (fun (declared, _) -> cap_subsumes declared cap)
                    own_scopes
                in
                if relevant <> [] then begin
                  let unscoped = List.exists (fun (_, sc) -> sc = None) relevant in
                  let permitted =
                    List.exists (fun (_, sc) -> match sc with
                        | None -> true
                        | Some scope -> March_caps.Cap_scope.within ~scope path)
                      relevant
                  in
                  if (not unscoped) && not permitted then begin
                    let scopes =
                      List.filter_map (fun (_, sc) -> sc) relevant
                      |> List.sort_uniq String.compare
                    in
                    Err.error ~code:Err.Code.cap_scope_violation env.errors ~span:sp
                      (Printf.sprintf
                         "`%s` is scoped to %s, but this reads `%s`, which is \
                          outside it.\n\
                          hint: widen the scope in `needs`, or use a path \
                          within it."
                         cap
                         (String.concat " and "
                            (List.map (fun s -> "`" ^ s ^ "`") scopes))
                         path)
                  end
                end)
            (literal_path_uses [] body))
    (module_own_exprs decls);

  (* ── Name-scope violations (IO.Mut, IO.Registry) ── *)
  check_name_scopes env ~nested:(cap_qname_prefix <> "") decls;

  (* Each use carries the code it sits in, as the subject of a sentence
     ("`greet`", "the `Inc` handler of actor `Counter`"), so the missing-`needs`
     error can name it (specs/plans/2026-11-02-diagnostics-depth-plan.md §F1). *)
  let body_cap_uses : (string * Ast.span * string) list =
    let all = List.concat_map (function
      | Ast.DFn (def, dfn_sp) ->
        let subject =
          Printf.sprintf "`%s`"
            (match arity_mangled_base def.fn_name.txt with
             | Some base -> base | None -> def.fn_name.txt) in
        let per_clause = List.map (fun clause ->
          List.filter_map (fun (call_name, call_span) ->
            match cap_of_builtin_call call_name with
            | Some cap_name -> Some (cap_name, call_span, subject)
            | None -> None
          ) (March_ast.Calls.builtin_candidate_calls
               ~bound:(fn_clause_param_names clause) clause.Ast.fc_body)
        ) def.fn_clauses in
        let qname = cap_qname def.fn_name.txt in
        (* Default-argument expressions count as this function's own: the
           default is evaluated at every call site that omits the parameter.
           This arm only sees them when the typechecker runs on an UNdesugared
           module (the LSP's analysis route); the production pipeline desugars
           first, and there the default has already moved into an arity-mangled
           [f$N] body, which the base-name alias below re-attaches to [f].
           Both routes are covered so neither can silently truncate. *)
        let own_caps =
          List.concat_map (List.map (fun (c, _, _) -> c)) per_clause
          @ List.concat_map
              (fun (c : Ast.fn_clause) ->
                 List.concat_map (builtin_caps_of_expr ~bound:(fn_clause_param_names c))
                   (default_param_exprs c))
              def.fn_clauses
        in
        (* Guards are part of the function too: a guard calling an impure
           helper is as much a reference as the body is. *)
        let own_refs =
          List.concat_map (fun (c : Ast.fn_clause) ->
              let bound = fn_clause_param_names c in
              List.map (fun e -> (bound, e))
                (c.Ast.fc_body :: Option.to_list c.Ast.fc_guard
                 @ default_param_exprs c))
            def.fn_clauses
        in
        let closure_caps =
          own_caps @ List.concat_map (fun (bound, e) -> entry_caps_of_expr ~bound e) own_refs in
        if claim_entry_key qname dfn_sp then begin
          record_fn_caps qname closure_caps;
          record_body_caps qname dfn_sp own_caps;
          record_fn_refs qname own_refs
        end;
        (* `@[net_dest(p)]`: remember which argument is the URL, for the
           literal-target checks ([Scoped_literal_check.url_arg]). *)
        (match March_caps.Net_dest.net_dest_attr def.fn_attrs, def.fn_clauses with
         | Some p, c :: _ ->
           List.iteri (fun i n -> if n = p then Hashtbl.replace env.net_dest_params qname i)
             (List.map (function
                  | Ast.FPNamed prm | Ast.FPDefault (prm, _) -> prm.Ast.param_name.txt
                  | Ast.FPPat (Ast.PatVar n) -> n.txt
                  | Ast.FPPat _ -> "") c.Ast.fc_params)
         | _ -> ());
        record_restricts ~owner:qname own_refs;
        (match arity_mangled_base def.fn_name.txt with
         | None -> ()
         | Some base ->
           let base_qname = cap_qname base in
           if claim_entry_key base_qname dfn_sp then begin
             record_fn_caps base_qname closure_caps;
             record_body_caps base_qname dfn_sp own_caps;
             record_fn_refs base_qname own_refs
           end);
        List.concat per_clause
      | Ast.DLet (_vis, b, _) ->
        List.filter_map (fun (call_name, call_span) ->
          match cap_of_builtin_call call_name with
          | Some cap_name -> Some (cap_name, call_span, "this module-level `let`")
          | None -> None
        ) (March_ast.Calls.builtin_candidate_calls b.Ast.bind_expr)
      (* C1 fix (part 2): fold actor handler bodies into the SAME body-scan
         this branch already performs for DFn/DLet, rather than a second/
         parallel AST walk — a handler doing undeclared IO must trip the
         same "capability not declared in needs" diagnostic (Check 1b,
         below) that a plain function body would. Cap-closure recording for
         handlers already happened above in [used_caps]'s DActor branch (so
         it isn't duplicated here); this only needs to surface the
         (cap, span) pairs for the Check 1b/Check 2 diagnostics. *)
      | Ast.DActor (_, aname, actor, _) ->
        List.concat_map (fun (h : Ast.actor_handler) ->
            let subject =
              Printf.sprintf "the `%s` handler of actor `%s`" h.Ast.ah_msg.txt aname.Ast.txt in
            List.filter_map (fun (call_name, call_span) ->
              match cap_of_builtin_call call_name with
              | Some cap_name -> Some (cap_name, call_span, subject)
              | None -> None
            ) (March_ast.Calls.builtin_candidate_calls
                 ~bound:(List.map (fun (p : Ast.param) -> p.Ast.param_name.txt) h.Ast.ah_params)
                 h.Ast.ah_body)
          ) (Ast.actor_body_handlers actor)
      | _ -> []
    ) decls in
    (* Drop capability uses that belong to the standard library rather than to
       this module.  Without this, prelude's own calls (it is unwrapped into
       global scope, so its decls ride in the entry module's list AHEAD of the
       user's) win the dedup below and carry a stdlib span, which the driver
       then filters out — generating the warning and discarding it.  See
       [stdlib_source_files]. *)
    let all = List.filter (fun (_, sp, _) -> not (span_is_stdlib sp)) all in
    (* The first use of each capability, in source order. *)
    let all =
      List.stable_sort (fun (_, (a : Ast.span), _) (_, (b : Ast.span), _) ->
          compare (a.start_line, a.start_col) (b.start_line, b.start_col)) all in
    List.rev (List.fold_left (fun acc (cap_name, sp, subj) ->
      if List.exists (fun (c, _, _) -> c = cap_name) acc then acc
      else (cap_name, sp, subj) :: acc
    ) [] all)
  in
  (* Extern-implied caps: any DExtern → needs IO.Foreign; any blocking extern fn → needs IO.Foreign.Blocking *)
  let extern_cap_uses : (string * Ast.span) list =
    List.concat_map (function
      | Ast.DExtern (edef, sp) ->
        let base = [("IO.Foreign", sp)] in
        let has_blocking = List.exists (fun ef -> ef.Ast.ef_blocking) edef.ext_fns in
        List.iter (fun (ef : Ast.extern_fn) ->
            let qname = cap_qname ef.ef_name.txt in
            let own = if ef.Ast.ef_blocking then ["IO.Foreign"; "IO.Foreign.Blocking"] else ["IO.Foreign"] in
            record_fn_caps qname own
          ) edef.ext_fns;
        if has_blocking then base @ [("IO.Foreign.Blocking", sp)] else base
      | _ -> []
    ) decls
    |> List.fold_left (fun acc (cap_name, sp) ->
      if List.mem_assoc cap_name acc then acc else (cap_name, sp) :: acc
    ) []
  in
  let cap s = MPCode ("Cap(" ^ s ^ ")") in
  (* Check 1: every Cap(X) must be covered by a declared need.
     Exception: the declaring module of a proof cap implicitly satisfies its own needs —
     `proof cap X` in mod M auto-covers `needs M.X` so the module needn't repeat itself. *)
  (* Every [Cap(X)] Check 1 is itself separately demanding (below).  Check
     1b's aggregation (further down) must drop any capability already
     SUBSUMED by one of these — else a `Cap(IO)` signature demands
     `needs IO` here while Check 1b separately demands `needs IO.Clock`,
     `needs IO.Console`, `needs IO.Random`, ... for the same body: `needs
     IO` alone already covers all of them, so `forge fix` applying both
     diagnostics writes four lines where one suffices. *)
  let check1_demanded_caps = ref [] in
  let check1_reported = ref [] in
  List.iter (fun (cap_path, _fn_name, sp) ->
    let covered = List.exists (fun need -> cap_subsumes need cap_path) declared_needs in
    let self_declared = match List.assoc_opt cap_path env.proof_caps with
      | Some dm -> dm = mod_name.txt
      | None -> false
    in
    if not covered && not self_declared then begin
      check1_demanded_caps := cap_path :: !check1_demanded_caps;
      match List.assoc_opt cap_path env.proof_caps with
      | Some declaring_mod ->
        Err.error ~code:Err.Code.proof_cap_foreign env.errors ~span:sp
          (render_parts [
            cap cap_path; MPText " is a proof capability declared in module ";
            MPCode declaring_mod; MPText ".";
            MPBreak; MPText "Add "; MPCode ("needs " ^ cap_path);
            MPText " to module "; MPCode mod_name.txt; MPText " to acknowledge this dependency.";
            MPBreak; MPText "Only public functions of "; MPCode declaring_mod;
            MPText " can mint "; cap cap_path; MPText " — callers must receive it as a parameter." ])
      | None ->
        let fix = Err.FInsert {
            after_line = mod_name.March_ast.Ast.span.March_ast.Ast.start_line;
            text = "  needs " ^ cap_path } in
        let code = Err.Code.with_arg Err.Code.cap_needs cap_path in
        (* A body in this module doing what the capability covers is the use
           a reader should see first (§F1): the error points at it, and the
           signature naming `Cap(X)` becomes a label. *)
        (match List.find_opt (fun (c, _, _) -> cap_subsumes cap_path c) body_cap_uses with
         | Some (c, use_sp, subject) when not (List.mem cap_path !check1_reported) ->
           check1_reported := cap_path :: !check1_reported;
           Err.report env.errors
             { Err.severity = Err.Error; span = use_sp; code; fix = Some (Err.fix fix); notes = [];
               labels = [ { Err.lbl_span = sp;
                            lbl_message = Printf.sprintf "`Cap(%s)` is named here too" cap_path } ];
               message =
                 render_parts [
                   MPText (String.capitalize_ascii subject ^ " " ^ March_caps.Cap_lattice.action c ^ ", but module ");
                   MPCode mod_name.txt; MPText " declares no "; MPCode ("needs " ^ cap_path);
                   MPText ".";
                   MPBreak; MPText "help: add "; MPCode ("needs " ^ cap_path);
                   MPText " to the module body." ] }
         | _ ->
        Err.error_with_fix env.errors ~span:sp ~code ~fix
          (render_parts [
            cap cap_path; MPText " used in module "; MPCode mod_name.txt;
            MPText " but "; MPCode cap_path; MPText " is not declared in ";
            MPCode "needs"; MPText ".";
            MPBreak; MPText "help: add "; MPCode ("needs " ^ cap_path);
            MPText " to the module body." ]))
    end
  ) used_caps;
  (* Stdlib-only builtins used to be walked here beside Check 1b; the gate
     now fires at name resolution ([Typecheck.infer_expr]'s [EVar] arm), so
     it needs no declaration walk and misses no declaration kind. *)
  (* Check 1b: a body-scanned builtin call implying an undeclared capability.
     ERROR since 2026-08-06 (was warning-only).  `needs` was a hard floor for
     capability-PASSING code and merely advisory for a direct builtin call —
     which is the code most likely to abuse it.  Per-function transitive
     closure (#209) made the ceiling precise enough to enforce without
     collapsing every module to `needs IO`.

     Scope, stated because it is easy to over-read: this catches a DIRECT
     builtin call in a module body.  A stdlib-MEDIATED call (`File.read`
     rather than `file_read`) is invisible here and is caught by
     --cap-strict's ceiling over emitted TIR instead.  Check 1c below
     (extern -> IO.Foreign) is deliberately NOT flipped.

     Reported ONCE per module, not once per offending call site: a `main`
     that touches four undeclared capabilities used to produce four separate
     "does not declare" errors on top of the grant error, which already
     aggregates all four into one replacement signature. Accumulate every
     (cap, span) that fails the check across the whole walk, then emit a
     single diagnostic listing all of them with one multi-line insert fix —
     `forge fix` still applies it in one pass since it is one [FInsert]. *)
  let missing_needs =
    List.filter_map (fun (cap_path, sp, subject) ->
      let covered = List.exists (fun need -> cap_subsumes need cap_path) declared_needs in
      let self_declared = match List.assoc_opt cap_path env.proof_caps with
        | Some dm -> dm = mod_name.txt
        | None -> false
      in
      (* Already subsumed by a capability Check 1 is separately demanding
         (e.g. `Cap(IO)` subsumes `IO.Clock`/`IO.Console`/`IO.Random`) — skip
         it here so the two checks' fixes do not overlap; Check 1's own
         diagnostic above already covers this capability. *)
      let subsumed_by_check1 =
        List.exists (fun demanded -> cap_subsumes demanded cap_path)
          !check1_demanded_caps
      in
      if not covered && not self_declared && not subsumed_by_check1
      then Some (cap_path, sp, subject) else None
    ) body_cap_uses
  in
  (match missing_needs with
   | [] -> ()
   | (_ :: _) ->
     (* [body_cap_uses] holds each capability's first use in source order,
        so the head is the earliest offending call: the error points at real
        code, and names what that code is and does (§F1). *)
     let (first_cap, first_span, first_subject) = List.hd missing_needs in
     let caps = List.sort_uniq String.compare (List.map (fun (c, _, _) -> c) missing_needs) in
     let others = List.filter (fun c -> c <> first_cap) caps in
     (* Two renderings of the same capability set, for two different
        purposes: [fix_lines] is what `forge fix` literally splices into the
        module body (two-space indent, matching the module's own `needs`
        convention), and [display_lines] is what the diagnostic pane shows
        (eight-space indent, matching the sibling grant error's `fn main(...)`
        help block). *)
     let fix_lines = String.concat "\n" (List.map (fun c -> "  needs " ^ c) caps) in
     let display_lines =
       String.concat "\n" (List.map (fun c -> "        needs " ^ c) caps)
     in
     (* Every other capability's first use is a label saying what it does. *)
     let labels =
       List.filter_map (fun (c, sp, subject) ->
           if c = first_cap then None
           else Some { Err.lbl_span = sp;
                       lbl_message = Printf.sprintf "%s %s here (`needs %s`)" subject
                           (March_caps.Cap_lattice.action c) c })
         missing_needs in
     (* [~code] tags this diagnostic with the exact missing capability set so
        that a presentation-layer consumer (bin/main.ml) can recognise when
        [Cap_infer]'s call-site hint is reporting a fact already covered by
        this error's capability set (same module, capability in this code's
        set — no longer requiring the SAME span, since aggregation means
        this error's span is only the first offending call site, not every
        one Cap_infer might hint at), without either pass having to know
        about the other — see
        specs/progress/2026-08-10-capability-diagnostic-duplication.md and
        specs/progress/2026-08-13-aggregate-missing-needs-diagnostics.md.
        The message keeps "but module `M`" for that consumer's module match. *)
     Err.report env.errors
       { Err.severity = Err.Error; span = first_span; labels; notes = [];
         code = Err.Code.with_arg Err.Code.cap_needs (String.concat "," caps);
         fix = Some (Err.fix (Err.FInsert {
             after_line = mod_name.March_ast.Ast.span.March_ast.Ast.start_line;
             text = fix_lines }));
         message =
           Printf.sprintf
             "%s %s, but module `%s` declares no `needs %s`%s.\n\
              hint: add %s to the module body —\n\
              %s"
             (String.capitalize_ascii first_subject) (March_caps.Cap_lattice.action first_cap) mod_name.txt first_cap
             (match others with
              | [] -> ""
              | os ->
                Printf.sprintf "; its code also reaches %s"
                  (String.concat ", " (List.map (fun c -> Printf.sprintf "`%s`" c) os)))
             (if others = [] then "this" else "these")
             display_lines })
  ;
  (* Check 1c: extern blocks imply IO.Foreign (and IO.Foreign.Blocking for blocking fns).
     An ERROR since 2026-11-06: a module that calls C without declaring it made
     `forge audit` and `forge.caps.lock` blind to that dependency reaching C. *)
  List.iter (fun (cap_path, sp) ->
    let covered = List.exists (fun need -> cap_subsumes need cap_path) declared_needs in
    if not covered then
      Err.error_with_fix ~code:Err.Code.extern_needs_foreign env.errors ~span:sp
        ~fix:(Err.FInsert {
          after_line = mod_name.March_ast.Ast.span.March_ast.Ast.start_line;
          text = "  needs " ^ cap_path })
        (render_parts [
          MPText "The extern block in "; MPCode mod_name.txt;
          MPText " requires "; cap cap_path;
          MPText " but "; MPCode mod_name.txt; MPText " does not declare ";
          MPCode ("needs " ^ cap_path); MPText ".";
          MPBreak; MPText "hint: add "; MPCode ("needs " ^ cap_path);
          MPText " to the module body." ])
  ) extern_cap_uses;
  (* Check 2: every needs declaration must be used *)
  (* The capabilities this module's OWN functions reach TRANSITIVELY —
     including through a stdlib wrapper, which none of the source-level lists
     below can see (the stdlib deliberately declares no `needs`, so
     [env.module_caps] never carries its uses either).  Without this, the
     ceiling and Check 2 contradicted each other on the same line: a
     stdlib-mediated `pmap` REQUIRES `needs IO.Spawn` at the ceiling, and
     Check 2 then said "no function requires Cap(IO.Spawn) — help: remove",
     whose autofix re-breaks the build.  First hit minutes after the ceiling
     became the default (golden g43); filed as
     specs/todos/2026-08-08-unused-cap-warning-contradicts-ceiling.md.

     Same closure table Check 4 uses for imports, and it is [lazy] for the
     same reason: only a module that both declares a `needs` and fails every
     cheaper test below pays for the fixpoint.  Keyed by this module's
     DECLARED function names ([cap_qname], skipping stdlib-span decls) — not
     by key shape: at the entry module the prefix is empty, so prelude
     functions are keyed bare exactly like the user's own, and selecting by
     shape would fold the prelude's IO.Console into every module (the same
     trap [own_caps_of_this_module] documents). *)
  let own_transitive_caps : string list Lazy.t = lazy (
    let view = Lazy.force trans_closures in
    List.concat_map (fun (d : Ast.decl) ->
        match d with
        | Ast.DFn (fd, sp) when not (span_is_stdlib sp) ->
          (match closure_find view (cap_qname fd.Ast.fn_name.txt) with
           | Some caps -> caps | None -> [])
        | _ -> [])
      decls
    |> List.sort_uniq String.compare)
  in
  (* Same condition Check 4 below uses to defer an import. *)
  let has_deferred_import =
    List.exists (function
      | Ast.DUse (ud, _) ->
        not (List.mem_assoc
               (String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path))
               env.module_caps)
      | _ -> false) decls
  in
  List.iter (fun need ->
    let need_sp =
      let rec find_span = function
        | [] -> mod_name.span
        | Ast.DNeeds (caps, s) :: _
          when List.exists (fun (names, _) -> cap_path_of_names names = need) caps -> s
        | _ :: rest -> find_span rest
      in
      find_span decls
    in
    let used = List.exists (fun (cap_path, _, _) -> cap_subsumes need cap_path) used_caps
              || List.exists (fun (cap_path, _, _) -> cap_subsumes need cap_path) body_cap_uses
              || List.exists (fun (cap_path, _) -> cap_subsumes need cap_path) extern_cap_uses
              || List.exists (fun (_, req_caps) ->
                   List.exists (fun req_cap -> cap_subsumes need req_cap) req_caps
                 ) env.module_caps
              || List.exists (fun cap_path -> cap_subsumes need cap_path)
                   (Lazy.force own_transitive_caps)
              (* A function's own `needs` clause must lie within the module's
                 (`cap_bound_needs`), so a module line that a clause names is
                 required by it, not unused.  Since ocap phase 7b this is how
                 `main` asks for a kind the program reaches only through
                 other modules (`IO.Foreign` behind `Js.Dom`, say), which a
                 `Cap(IO.X)` parameter on `main` used to count for. *)
              || List.exists (function
                   | Ast.DFn (fd, _) ->
                     (match fd.Ast.fn_needs with
                      | Some (caps, _) ->
                        List.exists (fun (names, _) -> cap_subsumes need (cap_path_of_names names)) caps
                      | None -> false)
                   | _ -> false) decls in
    if not used then
      (* A deferred Check-4 import (an importee not analysed yet) will require
         the importee's whole declared set (fail-closed, see
         [check_deferred_imports]), possibly including this very [needs]:
         reporting it unused now would contradict that error, and the autofix
         would re-break the build.  Hold the verdict until the deferred imports
         are resolved. *)
      if has_deferred_import then
        env.deferred_unused_needs :=
          (mod_name.txt, need, need_sp) :: !(env.deferred_unused_needs)
      else warn_unused_needs env mod_name.txt need need_sp
  ) (List.filter (fun need -> not (List.mem need unknown_needs)) declared_needs);
  (* Check 2b: a `needs` wider than what the module does (`wide_needs`, a hint).
     Judged only on what this module itself is known to use, never on Check 2's
     "some module requires it" test, and left alone wherever the narrower line
     could be wrong:
     - the module holds `main`, whose `needs` is the authority the program
       asks for, not a record of its own code;
     - it holds tests, whose bodies have no capability row of their own;
     - it declares a protocol: a topology app has no `main` of its own, and
       forge writes one that runs under this module's `needs`;
     - an import is not analysed yet, so what it requires is not known;
     - a body has a `restrict` or a `mock`, which name kinds themselves. *)
  let holds_an_entry =
    List.exists (function
        | Ast.DFn (d, _) -> d.Ast.fn_name.Ast.txt = "main"
        | Ast.DTest _ | Ast.DDescribe _ | Ast.DSetup _ | Ast.DSetupAll _ | Ast.DApp _
        | Ast.DProtocol _ -> true
        | _ -> false) decls
  in
  let has_children need =
    March_caps.Cap_lattice.is_authority need
    && List.exists (fun (c, _) -> c <> need && cap_subsumes need c) March_caps.Cap_lattice.hierarchy
  in
  let clauses =
    List.filter_map (function
        | Ast.DNeeds (caps, sp) when not (span_is_stdlib sp) ->
          Some (List.map (fun (names, scope) -> (cap_path_of_names names, scope)) caps, sp)
        | _ -> None) decls
  in
  let candidates =
    List.concat_map (fun (entries, sp) ->
        List.filter_map (fun (need, scope) ->
            if scope = None && has_children need then Some (need, entries, sp) else None)
          entries)
      clauses
  in
  if candidates <> [] && not holds_an_entry && not has_deferred_import
     && not (List.exists
               (March_ast.Calls.exists_subexpr (function
                  | Ast.ERestrict _ | Ast.EMock _ -> true
                  | _ -> false))
               (module_own_exprs decls))
  then begin
    (* Every key recorded under this module: functions, impl methods, actor
       handlers, interface defaults and module-level bindings. *)
    let own_keys =
      let mine = if cap_qname_prefix = "" then "" else cap_qname_prefix ^ "." in
      (* An actor is also recorded under a flat name with no module in it
         ([Worker], [Topology__Anchor]), which looks like the entry module's
         own.  Of those the entry module owns the ones it declares. *)
      let own_actor_keys =
        List.concat_map (function
            | Ast.DActor (_, name, a, _) ->
              name.Ast.txt
              :: List.map (fun h -> name.Ast.txt ^ "_" ^ h.Ast.ah_msg.Ast.txt) a.Ast.actor_handlers
            | _ -> []) decls
      in
      let is_flat_actor k = mine = "" && k <> "" && k.[0] >= 'A' && k.[0] <= 'Z' && not (String.contains k '.') in
      let add k _ acc =
        if March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes k = mine
           && not (Hashtbl.mem env.stdlib_fns k)
           && (not (is_flat_actor k) || List.mem k own_actor_keys)
        then k :: acc else acc in
      List.sort_uniq String.compare
        (Hashtbl.fold add env.own_cap_closures (Hashtbl.fold add env.fn_refs []))
    in
    let view = Lazy.force trans_closures in
    let uses =
      List.map (fun (c, _, _) -> c) used_caps
      @ List.map (fun (c, _, _) -> c) body_cap_uses
      @ List.map fst extern_cap_uses
      @ Lazy.force own_transitive_caps
      @ List.concat_map (fun k -> Option.value ~default:[] (closure_find view k)) own_keys
      @ List.concat_map (function
          | Ast.DUse (ud, sp) ->
            import_required_caps ud sp
              (String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path))
          | Ast.DFn ({ Ast.fn_needs = Some (caps, _); _ }, _) ->
            List.map (fun (names, _) -> cap_path_of_names names) caps
          | _ -> []) decls
      |> List.sort_uniq String.compare
    in
    let others need = List.filter (fun n -> n <> need) declared_needs in
    List.iter (fun (need, entries, sp) ->
        let under = List.filter (fun c -> cap_subsumes need c) uses in
        let twice = List.length (List.filter (fun n -> n = need) declared_needs) > 1 in
        if under <> [] && not (List.mem need under) && not twice then begin
          let narrower =
            March_caps.Cap_lattice.normalize under
            |> List.filter (fun c -> not (List.exists (fun n -> cap_subsumes n c) (others need)))
          in
          let left = List.filter (fun (n, _) -> n <> need) entries in
          let rest =
            if List.exists (fun (_, scope) -> scope <> None) left then None
            else Some (List.map fst left)
          in
          hint_wide_needs env mod_name.txt need sp ~narrower ~rest
        end)
      candidates
  end;
  (* Check 3 (the `cap_root_broad` hint, "narrow `Cap(IO)` to a sub-capability")
     was removed in ocap phase 7b: a `Cap(IO)` parameter is now the error
     `cap_param_retired`, and suggesting a narrower `Cap(...)` value would be
     wrong advice beside it. *)
  (* Check 4: transitive — every module we `use` that declares `needs` must be covered *)
  List.iter (function
    | Ast.DUse (ud, sp) ->
      let imported = String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path) in
      (* Demand-driven (see [import_required_caps]): only what the functions
         this module actually references from [imported] require, not the
         imported module's whole set.  The per-cap [covered] loop, the
         diagnostic text and its span are unchanged — only the SET of required
         capabilities narrowed. *)
      (* The importee has not been analysed yet (a mutually importing group:
         one member is always checked first): its caps are not known now, so
         queue the import for [check_deferred_imports] instead of silently
         checking nothing. *)
      if not (List.mem_assoc imported env.module_caps) then
        env.deferred_check4 :=
          (mod_name.txt, declared_needs, imported, sp, import_used_names env sp)
          :: !(env.deferred_check4);
      (match (match import_required_caps ud sp imported with
              | [] -> None | caps -> Some caps) with
       | None -> ()
       | Some req_caps ->
         List.iter (fun req_cap ->
           let covered =
             List.exists (fun need -> cap_subsumes need req_cap) declared_needs
           in
           if not covered then
             Err.error ~code:Err.Code.import_cap_missing env.errors ~span:sp
               (render_parts [
                 MPText "Module "; MPCode mod_name.txt; MPText " imports ";
                 MPCode imported; MPText " which requires "; cap req_cap;
                 MPText ", but "; MPCode req_cap; MPText " is not declared in ";
                 MPCode "needs"; MPText ".";
                 MPBreak; MPText "help: add "; MPCode ("needs " ^ req_cap);
                 MPText " to the module body." ])
         ) req_caps)
    | _ -> ()
  ) decls;
  (* Check 5: extern blocks require the declared capability to be in `needs` *)
  List.iter (function
    | Ast.DExtern (edef, sp) ->
      let cap_paths = cap_paths_in_surface_ty edef.ext_cap_ty in
      List.iter (fun cap_path ->
        let covered =
          List.exists (fun need -> cap_subsumes need cap_path) declared_needs
        in
        if not covered then
          Err.error ~code:Err.Code.extern_cap_missing env.errors ~span:sp
            (render_parts [
              MPText "extern block "; MPCode ("\"" ^ edef.ext_lib_name ^ "\"");
              MPText " uses "; cap cap_path;
              MPText ", but "; MPCode cap_path; MPText " is not declared in ";
              MPCode "needs"; MPText ".";
              MPBreak; MPText "help: add "; MPCode ("needs " ^ cap_path);
              MPText " to the module body." ])
      ) cap_paths
    | _ -> ()
  ) decls;
  (* Check 6: proof cap production enforcement.
     A function cannot return a proof cap unless it received it as a parameter, EXCEPT
     for public (`fn`) functions in the declaring module — those are the minting surface.
     Private (`pfn`) functions in the declaring module face the same restriction as external
     modules: they may pass a cap through but cannot produce one from nothing. *)
  List.iter (function
    | Ast.DFn (def, sp) ->
      let param_caps : string list =
        List.concat_map (fun c ->
          List.concat_map (fun p ->
            match p with
            | Ast.FPNamed { param_ty = Some t; _ } -> cap_paths_in_surface_ty t
            | _ -> []
          ) c.Ast.fc_params
        ) def.fn_clauses
      in
      let ret_tys = Option.to_list def.fn_ret_ty in
      List.iter (fun ret_ty ->
        List.iter (fun cap_path ->
          match List.assoc_opt cap_path env.proof_caps with
          | Some declaring_mod
            when (declaring_mod <> mod_name.txt
                  || def.fn_vis = Ast.Private)
              && not (List.mem cap_path param_caps) ->
            if declaring_mod = mod_name.txt then
              Err.error ~code:Err.Code.proof_cap_mint_private env.errors ~span:sp
                (render_parts [
                  MPText "The private function "; MPCode def.fn_name.txt;
                  MPText " in "; MPCode declaring_mod;
                  MPText " cannot mint "; cap cap_path; MPText ".";
                  MPBreak; MPText "Only public functions of "; MPCode declaring_mod;
                  MPText " can construct "; cap cap_path; MPText ".";
                  MPBreak; MPText "hint: make this function public, or accept ";
                  cap cap_path; MPText " as a parameter and pass it through." ])
            else
              Err.error ~code:Err.Code.proof_cap_return env.errors ~span:sp
                (render_parts [
                  MPText "The function "; MPCode def.fn_name.txt;
                  MPText " returns "; cap cap_path;
                  MPText " but "; cap cap_path; MPText " is a proof capability declared in ";
                  MPCode declaring_mod; MPText ".";
                  MPBreak; MPText "Only public functions of "; MPCode declaring_mod;
                  MPText " can construct "; cap cap_path; MPText ".";
                  MPBreak; MPText "hint: accept "; cap cap_path;
                  MPText " as a parameter and pass it through, or call a factory in ";
                  MPCode declaring_mod; MPText "." ])
          | _ -> ()
        ) (cap_paths_in_surface_ty ret_ty)
      ) ret_tys
    | _ -> ()
  ) decls;
  (* Check 7 — realtime exclusion.
     A function with `Tagged(_, Realtime)` cannot also hold `Alloc`, `IO` or
     `Panic` — those capabilities are excluded from realtime contexts by the
     narrowing rule in §3/§5.  It holds one by a `Cap(K)` parameter or, since
     ocap phase 7b retired those, by its `needs` clause. *)
  let is_realtime_tagged = function
    | Ast.TyCon ({txt="Tagged";_}, [_; Ast.TyCon ({txt="Realtime";_}, [])]) -> true
    | _ -> false
  in
  let is_excluded_cap = function
    | Ast.TyCon ({txt="Cap";_}, [Ast.TyCon ({txt=("Alloc"|"IO"|"Panic");_}, [])]) -> true
    | _ -> false
  in
  List.iter (function
    | Ast.DFn (def, sp) ->
      let all_param_tys = List.concat_map (fun c ->
        List.filter_map (fun p ->
          match p with
          | Ast.FPNamed { param_ty = Some t; _ } -> Some t
          | _ -> None
        ) c.Ast.fc_params
      ) def.fn_clauses in
      let has_realtime = List.exists is_realtime_tagged all_param_tys in
      let realtime_mixed ~verb ~held ~sp =
        Err.error ~code:Err.Code.realtime_mixed env.errors ~span:sp
          (render_parts [
            MPText "The function "; MPCode def.fn_name.txt;
            MPText " takes "; MPCode "Tagged(_, Realtime)";
            MPText (" but also " ^ verb ^ " "); MPCode held;
            MPText ".";
            MPBreak; MPText "Realtime functions cannot hold ";
            MPCode held;
            MPText " — allocation, IO, and panic are excluded from realtime contexts.";
            MPBreak; MPText "hint: remove "; MPCode held
          ])
      in
      if has_realtime then begin
        List.iter (fun t ->
          if is_excluded_cap t then begin
            let cap_name = match t with
              | Ast.TyCon (_, [Ast.TyCon ({txt;_}, [])]) -> txt
              | _ -> "?" in
            realtime_mixed ~verb:"takes" ~held:("Cap(" ^ cap_name ^ ")") ~sp
          end
        ) all_param_tys;
        match def.Ast.fn_needs with
        | None -> ()
        | Some (paths, nsp) ->
          List.iter (fun (p, _) ->
            match cap_path_of_names p with
            | ("Alloc" | "IO" | "Panic") as c ->
              realtime_mixed ~verb:"asks for" ~held:("needs " ^ c) ~sp:nsp
            | _ -> ()) paths
      end
    | _ -> ()
  ) decls;
  (* Check 8 - migrate_state must be IO-free, Phase5C-C.5.
     State-migration functions, the actor_lower plus _migrate_state naming
     convention, see is_migrate_fn_name, run during the hot-migration window,
     ahead of any pending user messages; doing IO there is dangerous. Use the
     own-caps projection, env.own_cap_closures / fn_own_capability_closures,
     NOT the merged cap_closures: the merged closure folds in the module
     declared needs, typically present for the module handlers, which
     would falsely flag a migrate_state whose own body or signature touches
     no capability at all. *)
  let check_migrate_fn_io_free (qname : string) (sp : Ast.span) =
    let own_caps =
      Option.value ~default:[] (Hashtbl.find_opt env.own_cap_closures qname)
    in
    let is_msg =
      let has sfx =
        let nl = String.length qname and sl = String.length sfx in
        nl >= sl && String.sub qname (nl - sl) sl = sfx in
      has "_migrate_msg" || has "_migrate_msg__hcr" in
    let what = if is_msg then "migrate_msg" else "migrate_state" in
    (* The actor it migrates, by the runtime's convention
       (llvm_toplevel.ml): `counter_migrate_state` is `Counter`'s. *)
    let actor =
      let bare = match String.rindex_opt qname '.' with
        | Some i -> String.sub qname (i + 1) (String.length qname - i - 1)
        | None -> qname in
      let sfx = List.find_opt (fun sfx ->
          let nl = String.length bare and sl = String.length sfx in
          nl > sl && String.sub bare (nl - sl) sl = sfx)
          [ "_migrate_msg__hcr"; "_migrate_msg"; "_migrate_state" ] in
      match sfx with
      | Some sfx -> Some (String.capitalize_ascii
                            (String.sub bare 0 (String.length bare - String.length sfx)))
      | None -> None in
    if own_caps <> [] then
      Err.report env.errors
        { Err.severity = Err.Error; span = sp; labels = [];
          code = Err.Code.io_not_allowed; fix = None;
          message = render_parts (
              [ MPCode qname ]
              @ (match actor with
                  | Some a -> [ MPText " migrates actor "; MPCode a;
                                MPText (if is_msg then "'s queued messages, and " else "'s state, and ") ]
                  | None -> [ MPText " is a hot-reload migration, and " ])
              @ [ MPCode what; MPText " must be IO-free, but it calls capabilities that need ";
                  MPCode (String.concat ", " own_caps); MPText ".";
                  MPBreak; MPText (if is_msg
                                   then "A message migration runs inside the actor's receive loop, converting a message that is already queued."
                                   else "A state migration runs during the hot-migration window, before user messages.") ]);
          notes = [ render_parts (
              [ MPText "Move the side effects into a handler" ]
              @ (match actor with Some a -> [ MPText " of "; MPCode a ] | None -> [])
              @ [ MPText ", which runs after the migration completes." ]) ] }
  in
  (* The shape the runtime relies on (DD step 6, plan II.4.8): exactly one
     parameter, annotated with the OLD message type, and an annotated
     `Option(<Actor>.Msg)` return -- None drops the message on purpose. *)
  let check_migrate_msg_shape (def : Ast.fn_def) (sp : Ast.span) =
    let name = def.Ast.fn_name.txt in
    let nl = String.length name and sl = String.length "_migrate_msg" in
    if nl > sl && String.sub name (nl - sl) sl = "_migrate_msg" then begin
      let ok_params = match def.Ast.fn_clauses with
        | [ { Ast.fc_params = [ Ast.FPNamed { Ast.param_ty = Some _; _ } ]; _ } ] -> true
        | _ -> false in
      let ok_ret = match def.Ast.fn_ret_ty with
        | Some (Ast.TyCon ({ Ast.txt = "Option"; _ }, [ _ ])) -> true
        | _ -> false in
      if not (ok_params && ok_ret) then
        Err.error ~code:Err.Code.migrate_msg_shape env.errors ~span:sp
          (render_parts [
            MPCode name; MPText " is a hot-reload message migration, and must be written as";
            MPBreak; MPCode (name ^ "(m : <old message type>) : Option(<Actor>.Msg)");
            MPText ", with one clause.";
            MPBreak; MPText "hint: `forge hot-reload migrate-msg-stub <Actor>` writes one from the running version's handlers." ])
    end
  in
  List.iter (function
    | Ast.DFn (def, sp) when is_migrate_fn_name def.fn_name.txt ->
      check_migrate_msg_shape def sp;
      check_migrate_fn_io_free (cap_qname def.fn_name.txt) sp
    (* An extern-declared fn following the migrate_state naming convention is
       equally recognized: its own caps were recorded under [ef_name.txt] by
       the extern-implied-caps pass above (any extern block is IO.Foreign,
       [blocking] adds IO.Foreign.Blocking), and that alone must fail the
       IO-free bound just like a body-scanned builtin call would for a DFn. *)
    | Ast.DExtern (edef, sp) ->
      List.iter (fun (ef : Ast.extern_fn) ->
        if is_migrate_fn_name ef.Ast.ef_name.txt then
          check_migrate_fn_io_free (cap_qname ef.Ast.ef_name.txt) sp
      ) edef.ext_fns
    | _ -> ()
  ) decls

(** [cap_in_solved_ty t] returns the RENDERED capability type — ["Cap(IO)"],
    ["ActorCap(_)"] — of the first capability found anywhere in the SOLVED
    type [t], or [None].  Callers print it verbatim; it is a whole type, not a
    bare path, because two constructors can appear here.

    Companion to [Cap_surface_ty.caps_in_ty], which walks the surface syntax a
    programmer wrote.  This one walks the internal, post-unification [ty] and
    so must [repr] through every node: a capability that arrives by
    unification rather than by annotation is precisely the case Check A exists
    to catch, and it is invisible without the deref.

    Exhaustive over [ty]'s constructors with no wildcard arm, for the reason
    given at the top of [Cap_surface_ty]. *)
let rec cap_in_solved_ty (t : ty) : string option =
  let first = List.fold_left
      (fun acc x -> match acc with Some _ -> acc | None -> cap_in_solved_ty x) None in
  match repr t with
  (* [ActorCap] is here as well as [Cap] (2026-08-06).  Forging a
     [VCap (pid, epoch)] out of JSON fabricates a live, send-capable reference
     to an ARBITRARY actor at an arbitrary epoch — the same class of hole as
     forging [Cap(IO)], and not covered by the IO lattice. *)
  | TCon (("Cap" | "ActorCap") as con, [inner]) ->
    (* Render the argument for the diagnostic.  An unsolved or structured
       argument renders as `_`: the position is still a capability position
       and still rejected — an un-pinned capability is not a safe capability —
       we simply cannot name it. *)
    Some (con ^ "(" ^ (match repr inner with TCon (p, []) -> p | _ -> "_") ^ ")")
  | TCon (_, args) -> first args
  | TArrow (a, b) -> first [a; b]
  | TTuple ts -> first ts
  | TRecord flds -> first (List.map snd flds)
  | TLin (_, t) -> cap_in_solved_ty t
  | TNatOp (_, a, b) -> first [a; b]
  | TRefine (base, _, _) -> cap_in_solved_ty base
  | TVar _ -> None      (* unsolved: nothing to name, nothing to report *)
  | TNat _ -> None      (* type-level natural *)
  | TChan _ -> None     (* session_ty carries no capability *)
  | TError -> None      (* already-reported error sentinel; stay quiet *)

(** The nominal type a `from_json` family call decodes TO, read out of the
    SOLVED result type, or [None] if nothing pinned it.

    [from_json] returns [Result(T, Json.DecodeError)]; [from_json_events]
    returns [Result((T, List(Event)), Json.DecodeError)], so the target is the
    first tuple component there. Anything else — an unsolved variable, a
    structural record, a shape this does not recognise — yields [None], which
    leaves the call exactly where it is today: resolved by Mono's single-impl
    fallback if only one impl is in scope, and reported as ambiguous if not.

    Returns the type's own name only. A [derive Json] on a parameterised type
    still registers one impl under the bare head name, which is the key both
    backends look up, so the arguments are deliberately not part of it. *)
let json_dispatch_head (env : env) (t : ty) : string option =
  (* A NAMED record type reaches here structurally, as [TRecord], not as the
     [TCon] its declaration produced — the same thing Mono works around with
     its [record_to_typename] table.  Recover the declared name by matching the
     solved field names against [env.records].
     Requires a UNIQUE match: two record types with identical field names are
     genuinely indistinguishable in this position, and guessing one would pick
     a decoder by coin flip.  [None] there falls back to the previous
     behaviour, which reports the call as unresolved rather than decoding as
     the wrong type. *)
  let record_type_name flds =
    let key = List.sort String.compare (List.map fst flds) in
    let matches =
      StrMap.fold (fun name (_params, decl_flds) acc ->
          if List.sort String.compare (List.map fst decl_flds) = key
          then name :: acc else acc)
        env.records []
    in
    (* One declaration is registered under BOTH its bare name and its
       module-qualified alias ("Point" and "FJ.Point"), so the raw candidate
       list is never a singleton for a record declared inside a module.
       Collapse to short names first: what survives is the set of distinct
       DECLARATIONS, and both backends key their implementation lookup on the
       short name anyway (`JsonFrom$Point.from_json`, `impl_tbl ("JsonFrom",
       "Point")`).
       Two genuinely different record types with the same field names still
       collapse to two short names and stay unresolved. Two same-SHORT-name
       types in different modules with identical fields would collapse to one;
       that is the pre-existing same-short-name collision case, which impl
       dispatch already keys on the short name, so this does not make it
       worse. *)
    let short n =
      match String.rindex_opt n '.' with
      | Some i -> String.sub n (i + 1) (String.length n - i - 1)
      | None -> n
    in
    let distinct =
      List.sort_uniq String.compare (List.map short matches) in
    match distinct with [ n ] -> Some n | _ -> None
  in
  match repr t with
  | TCon (n, _) -> Some n
  | TRecord flds -> record_type_name flds
  | _ -> None

let json_dispatch_target (env : env) (jname : string) (result_ty : ty)
  : string option =
  let head = json_dispatch_head env in
  match repr result_ty with
  | TCon ("Result", payload :: _) ->
    if jname = "from_json_events" then
      (match repr payload with
       | TTuple (t :: _) -> head t
       | _ -> None)
    else head payload
  | _ -> None

(** Capability unforgeability (R3), the call-site half.  [to_json] is checked
    on its argument, the [from_json] family on its result; see
    [env.json_cap_sites] for why this runs deferred and why it inspects the
    instantiated arrow.

    An application whose relevant position never got pinned leaves a [TVar],
    which [cap_in_solved_ty] reports as [None] — silence.  That is deliberate:
    an unpinned result is a program that never used the decoded value as a
    capability, and rejecting it would break ordinary polymorphic JSON code.
    The forge only becomes a forge once something pins the type, and pinning
    is exactly what this sweep waits for. *)
let check_json_cap_sites (env : env) : unit =
  List.iter (fun (sp, f_ty, jname) ->
      let encoding = (jname = "to_json") in
      let inspected =
        match repr f_ty with
        | TArrow (a, b) -> if encoding then a else b
        (* Not an arrow: the builtin was referenced in a shape this recording
           did not anticipate.  Inspect the whole thing rather than skip it —
           silently ignoring an unrecognised shape is how a capability walk
           becomes a hole. *)
        | other -> other
      in
      match cap_in_solved_ty inspected with
      | None ->
        (* Clean: no capability anywhere in the position this builtin would
           construct.  Only now record where the call dispatches to.

           The two decisions are made HERE, together, on ONE value, on
           purpose.  [inspected] is the same solved type the guard just
           cleared, so a dispatch target can never be derived from a type the
           capability check did not see — the ordering is structural, not a
           convention a later edit can drift away from.  If this ever needs to
           move, the guard has to move with it.

           A second, independent barrier stands behind this one: [derive Json]
           refuses outright to generate a codec for a type with a capability
           anywhere in it (Desugar_derive's "Json" arm), so no
           `JsonFrom$T.from_json` implementation exists for such a T and there
           is nothing for a resolved dispatch to reach even if it were
           recorded. *)
        if jname <> "to_json" then
          (match json_dispatch_target env jname inspected with
           | Some tname ->
             (* A top-level type with its own identity is "Entry.T" here and
                plain `T` in the impl the backends look up. *)
             March_ast.Json_dispatch.record sp
               (Typecheck_nominal.path_name_of_identity tname)
           | None -> ())
      | Some cap_rendered ->
        let verb = if encoding then "serialized" else "deserialized" in
        Err.error ~code:Err.Code.cap_deserialize env.errors ~span:sp
          (render_parts [
            (* Already rendered as `Cap(X)` or `ActorCap(X)` by
               [cap_in_solved_ty] — do not wrap it again. *)
            MPCode cap_rendered;
            MPText (" cannot be " ^ verb ^ " — a capability may only be received, never constructed.");
            MPBreak;
            MPText "hint: "; MPCode jname;
            MPText " places no constraint on the type it produces, so it would fabricate authority from data. Receive the capability as a parameter and pass it through instead." ])
    ) !(env.json_cap_sites)

(** A message type's SCHEMA HASH (build step 9): a digest of its structure,
    not its name -- a record's fields (name and type) in declaration order, a
    variant's constructors (sorted by name: the JSON tag is the constructor,
    so order does not reach the wire) with their argument types; a declared
    type they mention is expanded the same way (a back-reference for a
    recursive one), a builtin is its name. Two builds agree on the hash iff
    `derive Json` writes the same shape, so a receiver can tell a same-named
    type of another shape. [name] is the declaration as [json_dispatch_head]
    resolves it. *)
let schema_hash (env : env) (name : string) : string =
  let short n = match String.rindex_opt n '.' with
    | Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n in
  let find_record n =
    match StrMap.find_opt n env.records with
    | Some r -> Some r
    | None -> StrMap.find_opt (short n) env.records
  in
  (* The hash covers every key a constructor is known under, so a key added for
     lookups alone would change the wire schema.  `App.Msgs.Cold`, the entry
     module's nested `Msgs.Cold` as another file spells it, is one
     ([Typecheck.under_entry_name]). *)
  let entry_spelling c =
    env.entry_file <> ""
    && (match String.split_on_char '.' c with
        | _ :: _ :: _ :: _ ->
          let entry = env.current_module ^ "." in
          String.starts_with ~prefix:entry c
          && (let n = String.length entry in
              let below = String.sub c n (String.length c - n) in
              match String.index_opt below '.' with
              | Some i -> is_program_module (entry ^ String.sub below 0 i)
              | None -> false)
        | _ -> false) in
  let ctors_of n =
    let s = short n in
    StrMap.fold (fun c infos acc ->
        if entry_spelling c then acc else
        match List.find_opt (fun ci -> ci.ci_type = s) infos with
        | Some ci -> (c, ci.ci_arg_tys) :: acc
        | None -> acc) env.ctors []
    |> List.sort (fun (a, _) (b, _) -> compare a b)
  in
  let rec key seen (t : Ast.ty) =
    match t with
    | Ast.TyCon (c, args) ->
      let base = if args = [] then "" else "(" ^ String.concat "," (List.map (key seen) args) ^ ")" in
      if List.mem c.txt seen then "@" ^ short c.txt ^ base
      else (match def (c.txt :: seen) c.txt with
          | Some d -> d ^ base
          | None -> short c.txt ^ base)
    | Ast.TyVar v -> "'" ^ v.txt
    | Ast.TyTuple ts -> "(" ^ String.concat "," (List.map (key seen) ts) ^ ")"
    | Ast.TyArrow (a, b) -> "(" ^ key seen a ^ "->" ^ key seen b ^ ")"
    | Ast.TyRecord fs -> "{" ^ String.concat "," (List.map (fun ((f : Ast.name), t) -> f.txt ^ ":" ^ key seen t) fs) ^ "}"
    | Ast.TyLinear (_, t) -> key seen t
    | _ -> "?"
  and def seen n =
    match find_record n with
    | Some (_, fields) -> Some ("{" ^ String.concat "," (List.map (fun (f, t) -> f ^ ":" ^ key seen t) fields) ^ "}")
    | None ->
      (match ctors_of n with
       | [] -> None
       | cs -> Some ("<" ^ String.concat "|" (List.map (fun (c, ts) -> c ^ "(" ^ String.concat "," (List.map (key seen) ts) ^ ")") cs) ^ ">"))
  in
  let body = match def [ name; short name ] name with Some d -> d | None -> short name in
  Digest.to_hex (Digest.string body)

(** The first resource handle a message type holds, at any depth (ocap
    phase 2b, Task 13): the solved type itself, then every declaration it
    names, expanded through record fields and constructor arguments the way
    [schema_hash] expands them.  The handle types are
    [Cap_surface_ty.handle_type_spellings], the list `derive Json` refuses
    too.  Every spelling is judged by identity, not by name: a program's own
    type named like a handle box ([Socket], [Listener], [Process]) or like a
    stdlib wrapper ([UdpSocket], [TlsConn], [TlsCtx], [WsSocket]) gets a
    qualified identity from [Typecheck_nominal], so a solved [TCon] is a
    handle only under the handle's exact bare name; in a declaration's
    surface types [Typecheck_nominal.refers_to_user_decl] says, by the
    written span, that a handle spelling means the program's own type.  (A
    nested user type in a check that carries the stdlib's declarations
    unmarked keeps its bare name; see [Typecheck_nominal.compute].)  The
    result is the handle's displayed name. *)
let handle_in_message (env : env) (msg_ty : ty) : string option =
  let short n = match String.rindex_opt n '.' with
    | Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n in
  let find_record n =
    match StrMap.find_opt n env.records with
    | Some r -> Some r
    | None -> StrMap.find_opt (short n) env.records in
  (* A constructor's [ci_type] is its type's identity
     ([Typecheck_nominal.decl_identity]): match it exactly first, so a
     program's own `App.UdpSocket` does not pick up the stdlib wrapper's
     `Socket` argument; the short name is the fallback for a type whose
     identity is bare. *)
  let ctor_args n =
    let with_type t =
      StrMap.fold (fun _ infos acc ->
          List.fold_left (fun acc ci -> if ci.ci_type = t then ci.ci_arg_tys @ acc else acc) acc infos)
        env.ctors [] in
    match with_type n with
    | [] when short n <> n -> with_type (short n)
    | args -> args in
  let first f xs = List.find_map f xs in
  let rec in_ty seen (t : ty) =
    match repr t with
    | TCon (n, args) ->
      (match March_caps.Cap_surface_ty.handle_type_named n with
       | Some h when h = n -> Some h
       | _ -> (match first (in_ty seen) args with Some h -> Some h | None -> in_decl seen n))
    | TTuple ts -> first (in_ty seen) ts
    | TRecord fs -> first (fun (_, t) -> in_ty seen t) fs
    | TLin (_, t) -> in_ty seen t
    | TRefine (t, _, _) -> in_ty seen t
    | TArrow _ | TVar _ | TNat _ | TNatOp _ | TChan _ | TError -> None
  and in_ast seen (t : Ast.ty) =
    match t with
    | Ast.TyCon (c, args) ->
      (match March_caps.Cap_surface_ty.handle_type_named c.txt with
       | Some h when not (Typecheck_nominal.refers_to_user_decl c) -> Some h
       | _ -> (match first (in_ast seen) args with Some h -> Some h | None -> in_decl seen c.txt))
    | Ast.TyTuple ts -> first (in_ast seen) ts
    | Ast.TyRecord fs -> first (fun (_, t) -> in_ast seen t) fs
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) -> in_ast seen t
    | Ast.TyRefine (t, _, _) -> in_ast seen t
    | Ast.TyArrow _ | Ast.TyVar _ | Ast.TyNat _ | Ast.TyNatOp _ | Ast.TyChan _ -> None
  and in_decl seen n =
    if List.mem (short n) seen then None
    else
      let seen = short n :: seen in
      match find_record n with
      | Some (_, fields) -> first (fun (_, t) -> in_ast seen t) fields
      | None -> first (in_ast seen) (ctor_args n)
  in
  in_ty [] msg_ty

(** The typed remote send, the call-site half (stdlib/node.march).  For every
    recorded `Node.send(peer, to, msg)` or `Node.enqueue(q, to, msg, policy)` site: resolve `msg`'s solved type to
    the declaration it names, require that declaration to have a `derive Json`
    codec (a `JsonTo` impl -- the pseudo-interface [Desugar_derive] registers),
    and record the resolved name in [March_ast.Json_dispatch] under the call's
    span.  Both backends read that entry and rewrite the call to
    `Node.send_tagged(peer, to, "<name>", JsonTo$<short>.to_json(msg))` (or
    `Node.enqueue_tagged(q, to, "<name>", ..., policy)`).

    The wire tag is the name QUALIFIED by the declaring module when the
    declaration has one ("Outer.Inner.Ping"), so two nodes compiled from the
    same module tree mint the same string; the impl symbol uses the SHORT name
    because that is what impl dispatch keys on (see [json_dispatch_target]).
    The consumer derives the short name from the recorded one.

    Fail CLOSED, unlike [check_json_cap_sites]: an unresolved message type is
    not "never used", it is a send whose codec cannot be chosen, and a runtime
    `to_json: cannot determine type` is exactly the failure this call exists
    to remove.  So an unpinned or structurally anonymous type is an error
    naming the site. *)
let check_node_send_sites ~(entry : string) (env : env) : unit =
  let third_param f_ty =
    match repr f_ty with
    | TArrow (_, r1) ->
      (match repr r1 with
       | TArrow (_, r2) ->
         (match repr r2 with
          | TArrow (m, _) -> Some m
          | _ -> None)
       | _ -> None)
    | _ -> None
  in
  let short n =
    match String.rindex_opt n '.' with
    | Some i -> String.sub n (i + 1) (String.length n - i - 1)
    | None -> n
  in
  (* The declared name, module-qualified when the declaration is registered
     under a qualified alias too ("Point" and "FJ.Point" -- see
     [json_dispatch_target]).  Records live in [env.records]; a variant type
     is in [env.types] only, so both are consulted.  The longest qualified
     key wins: a nested module registers "Inner.T" and "Outer.Inner.T". *)
  let qualified_name n =
    let s = short n in
    let suffix = "." ^ s in
    let ends_with k =
      let lk = String.length k and ls = String.length suffix in
      lk > ls && String.sub k (lk - ls) ls = suffix
    in
    let keys =
      StrMap.fold (fun k _ acc -> if ends_with k then k :: acc else acc) env.records []
      @ StrMap.fold (fun k _ acc -> if ends_with k then k :: acc else acc) env.types []
    in
    let chosen =
      match List.sort (fun a b -> compare (String.length b) (String.length a)) keys with
      | k :: _ -> k
      | [] -> n
    in
    (* The entry module's own name is unwrapped, as it is for a nested type
       (`Msgs.Ping`, not `App.Msgs.Ping`): a type declared at the entry
       module's top level is registered under "App.Note" too, and minting
       that made the tag depend on what each PROGRAM's entry module is called
       -- two nodes built from different entry files could never agree on it. *)
    let prefix = entry ^ "." in
    let le = String.length prefix and lc = String.length chosen in
    if entry <> "" && lc > le && String.sub chosen 0 le = prefix
    then String.sub chosen le (lc - le)
    else chosen
  in
  let has_json_codec s =
    List.exists (fun t ->
        match json_dispatch_head env t with
        | Some n -> short n = s
        | None -> false) !(env.json_codecs)
  in
  (* The message type: the third parameter of `Node.send` / `Node.enqueue`;
     for a witness form (`Node.accepts(d, witness)` and the schema forms of
     build step 9) the witness function's parameter. *)
  let message_ty callee f_ty =
    let witness_param w = match repr w with TArrow (m, _) -> Some m | _ -> None in
    match March_ast.Json_dispatch.witness_arg callee with
    | Some 0 -> (match repr f_ty with TArrow (w, _) -> witness_param w | _ -> None)
    | Some _ ->
      (match repr f_ty with
       | TArrow (_, r1) ->
         (match repr r1 with
          | TArrow (w, _) -> witness_param w
          | _ -> None)
       | _ -> None)
    | None -> third_param f_ty
  in
  (* A generated `@[remote]` dispatch tests each payload type twice (its
     tag, then its schema) at spans no excerpt can show: report the type once,
     at each handler's annotation of it ([DActor] records them). *)
  let remote_reported = Hashtbl.create 4 in
  (* The fix the note describes: `derive Json for T` on the line after
     [T]'s declaration, at its indentation, when [T] is declared in the file
     the error is reported in. *)
  let derive_json_fix (at : Ast.span) s =
    match Hashtbl.find_opt env.decl_sites ("type:" ^ s) with
    | Some (tsp : Ast.span) when tsp.Ast.start_line > 0 && tsp.Ast.file = at.Ast.file ->
      Some (Err.fix (Err.FInsert { after_line = tsp.Ast.end_line;
                                   text = String.make tsp.Ast.start_col ' ' ^ "derive Json for " ^ s }))
    | _ -> None in
  (* The handlers annotated with payload type [s], as ("Actor.Msg", span). *)
  let remote_payload_sites s =
    let sfx = ":" ^ s in
    Hashtbl.fold (fun k (tsp : Ast.span) acc ->
        let lk = String.length k and ls = String.length sfx and pfx = "remotepayload:" in
        let lp = String.length pfx in
        if lk > lp + ls && String.sub k 0 lp = pfx && String.sub k (lk - ls) ls = sfx then
          (String.sub k lp (lk - lp - ls), tsp) :: acc
        else acc) env.decl_sites []
    |> List.sort (fun (_, a) (_, b) -> compare a b) in
  let split_handler handler =
    match String.index_opt handler '.' with
    | Some i -> String.sub handler 0 i,
                String.sub handler (i + 1) (String.length handler - i - 1)
    | None -> handler, handler in
  let remote_codec_missing sp s =
    if not (Hashtbl.mem remote_reported s) then begin
      Hashtbl.add remote_reported s ();
      let sites = remote_payload_sites s in
      match sites with
      | [] ->
        Err.error ~code:Err.Code.codec_missing env.errors ~span:sp
          (render_parts [
              MPCode "@[remote]"; MPText " needs a JSON codec for "; MPCode s;
              MPText ", and none is derived."])
      | (handler, tsp) :: _ ->
        let actor, msg = split_handler handler in
        Err.report env.errors
          { Err.severity = Err.Error; span = tsp;
            message = render_parts [
                MPText "The "; MPCode "@[remote]"; MPText " actor "; MPCode actor;
                MPText " receives "; MPCode msg; MPText " from other nodes as a ";
                MPCode s; MPText ", which has no JSON codec.";
                MPBreak;
                MPText "A remote message crosses the network as JSON, and its type's name is its wire tag."];
            labels = []; code = Err.Code.codec_missing; fix = derive_json_fix tsp s;
            notes = [ render_parts [
                MPText "Add "; MPCode ("derive Json for " ^ s);
                MPText " next to its declaration."] ] }
    end
  in
  List.iter (fun (sp, raw_callee, f_ty) ->
      (* A witness site is generated by `@[remote]`: name what the user
         wrote, the actor's remote handler, not the intrinsic. *)
      let callee =
        if March_ast.Json_dispatch.witness_arg raw_callee <> None && raw_callee <> "Node.schema_of"
        then "@[remote] dispatch" else raw_callee in
      match message_ty raw_callee f_ty with
      | None ->
        (* Not a three-arrow: the callee itself did not resolve (an unknown
           module, say), which is already reported at the site.  Nothing to
           add. *)
        ()
      | Some msg_ty ->
        (match handle_in_message env msg_ty with
         | Some handle ->
           (* Checked before the codec: `derive Json` refuses a type holding
              a handle, so the codec IS missing, but "derive Json for T" is
              advice that cannot be taken. *)
           let shown = match json_dispatch_head env msg_ty with
             | Some n -> short n | None -> pp_ty (repr msg_ty) in
           let headline = [
             MPCode handle; MPText " cannot be sent to another node: a handle names a resource on this node.";
             MPBreak ] in
           let note = render_parts [
               MPText "Keep the "; MPCode handle;
               MPText " on this node and send what the other node needs to know instead: a path, an address, or a ";
               MPCode "GlobalPid.Pid"; MPText " of an actor here that owns the resource."] in
           let report span detail =
             Err.report env.errors
               { Err.severity = Err.Error; span; labels = [];
                 code = Err.Code.handle_not_sendable; fix = None;
                 message = render_parts (headline @ detail); notes = [ note ] } in
           if callee = "@[remote] dispatch" then begin
             (* A generated dispatch tests each payload twice, at spans no
                excerpt can show: report the type once, at the handler's
                annotation of it, as [remote_codec_missing] does. *)
             if not (Hashtbl.mem remote_reported shown) then begin
               Hashtbl.add remote_reported shown ();
               match remote_payload_sites shown with
               | (handler, tsp) :: _ ->
                 let actor, msg = split_handler handler in
                 report tsp [
                   MPText "The "; MPCode "@[remote]"; MPText " actor "; MPCode actor;
                   MPText " receives "; MPCode msg; MPText " from other nodes as a ";
                   MPCode shown; MPText ", which holds a "; MPCode handle; MPText "."]
               | [] ->
                 report sp [
                   MPCode "@[remote]"; MPText " receives a value of type "; MPCode shown;
                   MPText ", which holds a "; MPCode handle; MPText "."]
             end
           end
           else if (match repr msg_ty with
               | TCon (n, _) -> March_caps.Cap_surface_ty.handle_type_named n <> None
               | _ -> false) then
             report sp [ MPText "The message "; MPCode callee; MPText " sends here is the handle itself."]
           else
             report sp [
               MPCode callee; MPText " sends a value of type "; MPCode shown;
               MPText ", which holds a "; MPCode handle; MPText "."]
         | None ->
        match json_dispatch_head env msg_ty with
         | None ->
           Err.report env.errors
             { Err.severity = Err.Error; span = sp; labels = [];
               code = Err.Code.codec_missing; fix = None;
               message = render_parts [
                   MPCode callee; MPText " cannot choose a codec for a message of type ";
                   MPCode (pp_ty (repr msg_ty)); MPText ".";
                   MPBreak;
                   MPText "A remote message crosses the network as JSON, and the name of its declared type is its wire tag."];
               notes = [ render_parts [
                   MPText "Send a value of a declared type with "; MPCode "derive Json"; MPText "."] ] }
         | Some name ->
           let s = short name in
           if has_json_codec s then begin
             March_ast.Json_dispatch.record sp (qualified_name name);
             March_ast.Json_dispatch.record_schema sp (schema_hash env name)
           end
           else if callee = "@[remote] dispatch" then
             remote_codec_missing sp s
           else
             Err.report env.errors
               { Err.severity = Err.Error; span = sp; labels = [];
                 code = Err.Code.codec_missing; fix = derive_json_fix sp s;
                 message = render_parts [
                     MPCode callee; MPText " needs a JSON codec for ";
                     MPCode s; MPText ", and none is derived.";
                     MPBreak;
                     MPText "A remote message crosses the network as JSON, and its type's name is its wire tag; a receiver decodes it with ";
                     MPCode "from_json"; MPText "."];
                 notes = [ render_parts [
                     MPText "Add "; MPCode ("derive Json for " ^ s);
                     MPText " next to its declaration."] ] })
    ) !(env.node_send_sites)

(** Validate every `proof cap X with T` clause.  Deferred rather than checked
    at the declaration because a capability may name a record type declared
    LATER in the same module, and [check_decl] folds declarations in source
    order.

    Silence when the clause resolves; otherwise say which of the two ways it
    failed, because "unknown type" and "declared, but not a record" want
    different fixes. *)
let check_cap_dict_decls (env : env) : unit =
  List.iter (fun (sp, cap_path, dict_name) ->
      match resolve_cap_dict_type env cap_path with
      | Some _ -> ()
      | None ->
        let qual =
          match List.assoc_opt cap_path env.proof_caps with
          | Some m when m <> "" -> m ^ "." ^ dict_name
          | _ -> dict_name
        in
        let known_type =
          StrMap.mem dict_name env.types || StrMap.mem qual env.types
        in
        if known_type then
          Err.error ~code:Err.Code.cap_dict_type env.errors ~span:sp
            (render_parts [
              MPText "A capability's dictionary type must be a RECORD type, but ";
              MPCode dict_name; MPText " is not one.";
              MPBreak;
              MPText "hint: a dictionary is the set of operations the capability \
                      authorizes, one function per field — e.g. ";
              MPCode "type Ops = { send : (Int) -> Int }"; MPText "." ])
        else
          Err.error ~code:Err.Code.cap_dict_type env.errors ~span:sp
            (render_parts [
              MPText "I don't know a type named "; MPCode dict_name;
              MPText " for the dictionary of "; MPCode ("Cap(" ^ cap_path ^ ")");
              MPText ".";
              MPBreak;
              MPText "hint: declare the record type in the same module as the \
                      capability." ])
    ) !(env.cap_dict_decl_sites)

(** Post-checking sweep: enforce the [cap_impl] gate.

    Supplying a dictionary is forging a capability's BEHAVIOUR — the same
    threat model [check_mint_cap_sites] defeats — so the rule starts from that
    gate as precedent and splits by capability kind:

    - PROOF CAP: allowed only inside a public [fn] of the declaring module.
      [mint_cap]'s rule, unchanged.  A dictionary is strictly MORE authority
      than a mint (it decides what the capability does, not merely that it
      exists), so it cannot be looser; and the declaring module already defines
      the meaning of its own operations, so it is not an escalation either.
    - IO CAP: there is no declaring module, so the rule above has nothing to
      bind to.  Admitted only under [--test] ([Typecheck_env.test_build]).

    An UNPINNED result is rejected, not ignored: a [cap_impl] whose result never gets
    pinned is precisely the polymorphic-supplier forge ([forall a. _ -> Cap(a)]),
    a supplier that could re-implement every capability at once.  This mirrors
    [check_mint_cap_sites]'s third arm. *)
let check_cap_impl_sites (env : env) : unit =
  List.iter (fun (sp, rty, dict_ty, cur_fn_public, current_module) ->
      let err parts = Err.error ~code:Err.Code.cap_impl_invalid env.errors ~span:sp (render_parts parts) in
      match repr rty with
      | TCon ("Cap", [inner]) ->
        (match repr inner with
         | TCon (p, []) ->
           let declaring = List.assoc_opt p env.proof_caps in
           (* Gate first: on a refused site the dictionary's own type is not
              worth a second diagnostic. *)
           let gate_ok =
             match declaring with
             | Some declaring_mod ->
               if declaring_mod = current_module && cur_fn_public then true
               else begin
                 err [
                   MPText "cap_impl "; MPCode ("Cap(" ^ p ^ ")");
                   MPText " is only allowed inside a public function of its declaring module ";
                   MPCode declaring_mod; MPText ".";
                   MPBreak;
                   MPText "hint: supplying a dictionary decides what the capability \
                           DOES, so it is gated exactly like ";
                   MPCode "mint_cap"; MPText ". Expose a public factory in ";
                   MPCode declaring_mod; MPText " and call that instead." ];
                 false
               end
             | None ->
               (* Not a proof cap — an IO capability, which has no declaring
                  module to bind the rule to.  Ocap phase 7 retired IO
                  dictionaries: a test mocks an IO capability with a `mock`
                  block, which needs no capability value at all. *)
               err [
                 MPText "cap_impl "; MPCode ("Cap(" ^ p ^ ")");
                 MPText " is not allowed: an IO capability has no dictionary to \
                         attach.";
                 MPBreak;
                 MPText "hint: in a test, mock it with a block: ";
                 MPCode ("mock " ^ p ^ " with { ... } do ... end");
                 MPText ". To swap behaviour in ordinary code, declare your own \
                         capability with a dictionary (";
                 MPCode "proof cap Name with Ops";
                 MPText ") and route the operations through it." ];
               false
           in
           if gate_ok then begin
             match Cap_dict_resolve.dict_ty_of_cap env p with
             | None when declaring = None ->
               (* Reachable only under [--test]: the build-mode gate admitted an
                  IO capability, and then there is no declaration to check the
                  dictionary against, because an IO cap has no declaration site
                  a user owns.  Say so precisely rather than reusing the
                  proof-cap message, whose hint does not apply.

                  This is where mocking IO actually stops today, and the reason
                  is upstream of dictionaries: an IO builtin does not CONSUME
                  its capability ([println : String -> ()]; the requirement
                  lives in [Typecheck_builtins.builtin_cap_table]), so even a
                  dictionary that could be attached would never be consulted.
                  Closing this needs the cap-first migration of the builtins,
                  not more machinery here.  See
                  specs/todos/2026-08-31-cap-runtime-dictionaries.md. *)
               err [
                 MPText "There is no way to declare a dictionary type for ";
                 MPCode ("Cap(" ^ p ^ ")");
                 MPText " — an IO capability has no declaration site to carry a ";
                 MPCode "with"; MPText " clause.";
                 MPBreak;
                 MPText "hint: IO builtins do not take their capability as an \
                         argument (";
                 MPCode "println : (String) -> ()";
                 MPText "), so a dictionary attached here would never be \
                         consulted. Declare your own capability instead (";
                 MPCode "proof cap Name with Ops";
                 MPText ") and route the operations through it." ]
             | None ->
               err [
                 MPCode ("Cap(" ^ p ^ ")");
                 MPText " declares no runtime dictionary, so there is nothing for ";
                 MPCode "cap_impl"; MPText " to attach.";
                 MPBreak;
                 MPText "hint: declare one on the capability — ";
                 MPCode ("proof cap " ^ cap_bare_name p ^ " with SomeRecordType"); MPText "." ]
             | Some dict_decl ->
               (* Compare by UNIFICATION, not by name.  A record literal infers
                  to a structural [TRecord], while the declaration gives a
                  nominal [TCon], and a record type is registered under both its
                  bare and its module-qualified spelling
                  (typecheck.ml:5900-5901).  Comparing names produced the
                  useless diagnostic "declares its dictionary as `Ops`, but this
                  one is `Ops`"; [unify] already reconciles the two shapes via
                  [expand_record] and reports a precise per-field mismatch. *)
               Typecheck_unify.unify env ~span:sp dict_decl dict_ty
           end
         | _ ->
           err [
             MPText "cap_impl here does not have a determinable capability result type.";
             MPBreak;
             MPText "hint: cap_impl must produce a specific ";
             MPCode "Cap(Mod.Name)";
             MPText " fixed at the call site. A cap_impl captured in a generalized \
                     (let-bound) lambda is polymorphic in the capability — a supplier \
                     that could re-implement every capability at once — and is \
                     rejected. Attach directly, or fix the capability type (e.g. \
                     annotate the return)." ])
      | _ -> ()
    ) !(env.cap_impl_sites)

(** Post-checking sweep (Part 2): enforce the [mint_cap] gate for every recorded
    site, now that its result type is pinned by later unification.  [mint_cap(x)]
    typechecks iff its pinned result is [Cap(P)] with [P] a proof cap whose
    declaring module equals the site's enclosing module AND the site's enclosing
    fn is public.  A proof cap from another module or a mint in a private/non-
    declaring fn is rejected (unforgeability); a non-proof (IO) target is
    rejected too (IO authority is a `needs` request, not a value).  The enclosing
    fn/module context was captured at record time (unavailable now). *)
let check_mint_cap_sites (env : env) : unit =
  List.iter (fun (sp, rty, cur_fn_public, current_module) ->
      match repr rty with
      | TCon ("Cap", [inner]) ->
        (match repr inner with
         | TCon (p, []) ->
           (match List.assoc_opt p env.proof_caps with
            | Some declaring_mod ->
              if not (declaring_mod = current_module && cur_fn_public) then
                Err.error ~code:Err.Code.mint_cap_invalid env.errors ~span:sp
                  (render_parts [
                    MPText "mint_cap "; MPCode ("Cap(" ^ p ^ ")");
                    MPText " is only allowed inside a public function of its declaring module ";
                    MPCode declaring_mod; MPText ".";
                    MPBreak;
                    MPText "hint: to obtain "; MPCode ("Cap(" ^ p ^ ")");
                    MPText " elsewhere, receive it as a parameter and pass it through, or call a public factory in ";
                    MPCode declaring_mod; MPText "." ])
            | None ->
              (* mint_cap used to produce a non-proof (IO) cap — disallow. *)
              Err.error ~code:Err.Code.mint_cap_invalid env.errors ~span:sp
                (render_parts [
                  MPText "mint_cap is only for proof capabilities; an IO capability is not a value: ";
                  MPText "code uses the current authority, which "; MPCode "main"; MPText "'s ";
                  MPCode "needs"; MPText " clause asks for." ]))
         | _ ->
           (* Result is not a concrete cap constructor — an unbound (generalized)
              cap var that never got pinned to a specific proof cap.  This
              happens when the mint is inside a [let]-bound lambda that gets
              generalized to [forall a. _ -> Cap(a)]: such a value is a
              polymorphic cap producer that could mint ANY cap (a forge vector),
              so it is rejected regardless of the enclosing fn.  A mint whose
              target proof cap is fixed at the call site (direct mint, or an
              immediately-applied / type-annotated lambda) pins the result and
              is checked against the declaring-module + public gate above. *)
           Err.error ~code:Err.Code.mint_cap_invalid env.errors ~span:sp
             (render_parts [
               MPText "mint_cap here does not have a determinable proof-capability result type.";
               MPBreak;
               MPText "hint: mint_cap must produce a specific ";
               MPCode "Cap(Mod.Name)";
               MPText " fixed at the call site. A mint captured in a generalized (let-bound) lambda is polymorphic in the capability and is rejected — mint directly, or fix the capability type (e.g. annotate the return or apply the lambda in place)." ]))
      | _ -> ()
    ) !(env.mint_cap_sites)

(** [fn_capability_closures env] returns the per-function inferred IO-capability
    closure recorded by [check_module_needs] for every function checked so far
    in [env]'s lineage: [(fully_qualified_fn_name, normalized_cap_paths)] pairs,
    one per function ("Mod.fn" for [DFn]/actor-owning modules, "Mod.extern_fn"
    for FFI functions declared in an [extern] block). The list combines each
    function's own inferred requirements (Cap-typed signature, body-scanned
    builtin calls, extern-implied [IO.Foreign]/[IO.Foreign.Blocking]) with the
    caps that apply to every function in its module (declared [needs] and
    caps propagated in from imported modules per Check 4), normalized via
    [March_caps.Cap_lattice.normalize]. Order is unspecified (backed by a hashtable).
    Consumed by the (future) hot-deploy capability manifest. *)
let fn_capability_closures (env : env) : (string * string list) list =
  (* Sort by key: [Hashtbl.fold] iteration order is unspecified, so sorting
     gives downstream consumers (and any diagnostics derived from this list)
     a deterministic, run-to-run-stable order. *)
  Hashtbl.fold (fun k v acc -> (k, v) :: acc) env.cap_closures []
  |> List.sort (fun (a, _) (b, _) -> compare a b)

(** [fn_own_capability_closures env] returns each function's OWN inferred
    IO-capability closure — [(fully_qualified_fn_name, normalized_cap_paths)]
    pairs — WITHOUT the module-wide [needs]/import-propagated merge that
    [fn_capability_closures] performs. Use this projection, not the merged
    one, for any "is this one function IO-free" question (e.g. the
    migrate_state check): the merged closure attributes a module's
    handler-level [needs] to every function in the module, including a pure
    migrate_state, which would falsely fail such a check. Order is
    unspecified (backed by a hashtable). *)
(* [declared_cap_scopes env] — every [needs] declaration's capability paired
    with its optional path scope, as written in source.

    Used by [--cap-sandbox] to emit a SCOPED sandbox profile: an unscoped
    grant becomes a blanket allow, a scoped one becomes a subpath allow.
    Declarations rather than inferred use, because the scope is a policy the
    author states — inference can tell you a module reads files, not which
    directory it is permitted to read. *)

let declared_cap_scopes (env : env) : (string * string option) list =
  List.sort_uniq compare env.mod_need_scopes

(* [declared_net_scopes env ~entry_module] — each module's HOST scopes on
   IO.NetConnect, keyed like [module_caps] (the entry module, unwrapped by
   desugar, under [entry_module]).  [[]] means the module is not host-scoped:
   it declares no scoped IO.NetConnect, or it also holds an UNSCOPED grant
   covering IO.NetConnect (IO, IO.Network, IO.NetConnect), which permits any
   host.  An invalid scope was already reported by the DNeeds check and is
   skipped here. *)
let declared_net_scopes (env : env) ~(entry_module : string)
    : (string * March_caps.Host_scope.decl list) list =
  let decls_of (scopes : (string * string option) list) =
    let unscoped =
      List.exists
        (fun (c, sc) ->
           sc = None && March_caps.Cap_lattice.cap_subsumes c "IO.NetConnect")
        scopes
    in
    if unscoped then []
    else
      List.filter_map
        (fun (c, sc) ->
           match sc with
           | Some s when March_caps.Cap_scope.is_host_scopable c -> (
               match March_caps.Host_scope.parse_decl (Some s) with
               | Ok d -> Some d
               | Error _ -> None)
           | _ -> None)
        scopes
  in
  (entry_module, decls_of env.mod_need_scopes)
  :: List.map (fun (m, scopes) -> (m, decls_of scopes)) env.module_need_scopes

let fn_own_capability_closures (env : env) : (string * string list) list =
  (* Sort by key for the same determinism reason as [fn_capability_closures]. *)
  Hashtbl.fold (fun k v acc -> (k, v) :: acc) env.own_cap_closures []
  |> List.sort (fun (a, _) (b, _) -> compare a b)

(** Sorted-by-key public view of [fn_transitive_capability_closures_tbl] (the
    sort is for determinism, like [fn_capability_closures]). *)
let fn_transitive_capability_closures (env : env) : (string * string list) list =
  Hashtbl.fold (fun k v acc -> (k, v) :: acc)
    (fn_transitive_capability_closures_tbl env) []
  |> List.sort (fun (a, _) (b, _) -> compare a b)


(** Resolve the Check-4 imports [check_module_needs] queued because the
    importee had not been analysed yet.  Run once, after the whole module run,
    against the final [env.module_caps].

    FAIL-CLOSED: the importee's WHOLE declared set is required, not the
    demand-driven subset.  The importer was checked before the importee, so its
    bare references to the importee never resolved and filed no
    [ie_used_names]; the demand is unknowable without re-checking the importer
    (which would double-report every diagnostic in it).  This is stricter than
    the other declaration order for a pure-only reference, but only in a
    mutually-importing group whose importee is checked second, and stricter is
    the safe side of a capability floor.  The diagnostic text is Check 4's.

    The ENTRY module is the exception: every import of it is deferred, and its
    functions do resolve while the importer is checked, so what the import
    serves is known and only that is required. *)
let check_deferred_imports (env : env) : unit =
  let cap s = MPCode ("Cap(" ^ s ^ ")") in
  let pending = List.rev !(env.deferred_check4) in
  env.deferred_check4 := [];
  let entry = env.current_module in
  (* What an import requires, by module.  The entry module is not in
     [module_caps]: its set is [mod_needs], and its nested modules are keyed
     without its name.  Its functions' bare names did resolve while the
     importer was checked, so the demand is known, and only that is required
     (as [import_required_caps] does for a module analysed first). *)
  let caps_of_import imported used =
    match List.assoc_opt imported env.module_caps with
    | Some _ as caps -> caps
    | None when imported = entry && env.mod_needs <> [] ->
      let view = closure_view_of env in
      let demanded =
        List.concat_map (fun n ->
            let bare =
              match String.index_opt n '.' with
              | Some _ when String.starts_with ~prefix:(entry ^ ".") n ->
                String.sub n (String.length entry + 1) (String.length n - String.length entry - 1)
              | _ -> n in
            Option.value ~default:[] (closure_find view bare)) used in
      Some (List.filter (fun c ->
          List.exists (fun d -> cap_subsumes c d || cap_subsumes d c) demanded)
          env.mod_needs)
    | None when String.starts_with ~prefix:(entry ^ ".") imported ->
      List.assoc_opt
        (String.sub imported (String.length entry + 1)
           (String.length imported - String.length entry - 1))
        env.module_caps
    | None -> None in
  List.iter (fun (importer, declared_needs, imported, sp, used) ->
    match caps_of_import imported used with
    | None | Some [] -> ()
    | Some req_caps ->
      List.iter (fun req_cap ->
        if not (List.exists (fun need -> cap_subsumes need req_cap) declared_needs)
        then
          Err.error ~code:Err.Code.import_cap_missing env.errors ~span:sp
            (render_parts [
              MPText "Module "; MPCode importer; MPText " imports ";
              MPCode imported; MPText " which requires "; cap req_cap;
              MPText ", but "; MPCode req_cap; MPText " is not declared in ";
              MPCode "needs"; MPText ".";
              MPBreak; MPText "help: add "; MPCode ("needs " ^ req_cap);
              MPText " to the module body." ])
      ) req_caps
  ) pending;
  (* Check 2's held-back verdicts: a [needs] is unused only if no deferred
     import of its module requires it. *)
  let held = List.rev !(env.deferred_unused_needs) in
  env.deferred_unused_needs := [];
  List.iter (fun (importer, need, need_sp) ->
    let required =
      List.exists (fun (imp, _, imported, _, used) ->
        imp = importer &&
        (match caps_of_import imported used with
         | Some req_caps ->
           List.exists (fun c -> cap_subsumes need c || cap_subsumes c need) req_caps
         | None -> false))
        pending
    in
    if not required then warn_unused_needs env importer need need_sp
  ) held
