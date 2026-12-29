(** Dead code elimination pass.
    - Removes pure unused let bindings (converts impure ones to ESeq)
    - Removes top-level functions not reachable from main (with no entry point,
      seeds the entry module's own functions — see [root_names])
    Precondition: must run after Defun. ECallPtr post-Defun dispatches through
    apply-functions that are themselves reachable via EApp; running before Defun
    could eliminate lambda-lifted functions that ECallPtr would have reached. *)

module StringSet = Set.Make (String)

let iter_atom_name (k : string -> unit) : Tir.atom -> unit = function
  | Tir.AVar v    -> k v.Tir.v_name
  | Tir.ADefRef _ -> ()  (* global ref — not a local binding *)
  | Tir.ALit _    -> ()

(** Every name a LEAF expression (one with no sub-expression) refers to, a
    name once per occurrence; nothing for the others.  The single list of
    what counts as a reference: [free_vars], [free_names] and [dce_expr] all
    read it. *)
let iter_leaf_names (k : string -> unit) (e : Tir.expr) : unit =
  let atom = iter_atom_name k in
  match e with
  | Tir.EAtom a -> atom a
  | Tir.EApp (f, args) -> k f.Tir.v_name; List.iter atom args
  | Tir.ECallPtr (f, args) -> atom f; List.iter atom args
  | Tir.EAlloc (ty, atoms) ->
    (match ty with
     | Tir.TCon (clo, _) when Tir_names.is_clo_struct clo ->
       (* A closure allocation keeps its struct's deep-drop function alive: the
          LLVM backend registers it with the runtime, though nothing in the TIR
          calls it (Tir_names.clo_drop_fn_name). *)
       k (Tir_names.clo_drop_fn_name clo)
     | Tir.TCon (actor, _) when Tir_names.is_actor_struct_name actor ->
       (* Likewise an actor's state-release function, called by the runtime as
          the actor's thread exits. *)
       k (Tir_names.actor_drop_fn_name actor)
     | _ -> ());
    List.iter atom atoms
  | Tir.ETuple atoms | Tir.EStackAlloc (_, atoms) -> List.iter atom atoms
  | Tir.ERecord fields ->
    (* A record allocation keeps its deep-drop function alive: the LLVM
       backend registers it with the runtime under the record's shape id, for
       a release through an erased type (Tir_names.record_drop_fn_name). *)
    k (Tir_names.record_drop_fn_name
         (List.map (fun (n, a) -> (n, Tir_names.atom_ty a)) fields));
    List.iter (fun (_, a) -> atom a) fields
  | Tir.EField (a, _) -> atom a
  | Tir.EUpdate (a, fields) ->
    (match a with
     | Tir.AVar { Tir.v_ty = Tir.TRecord fs; _ } -> k (Tir_names.record_drop_fn_name fs)
     | _ -> ());
    atom a;
    List.iter (fun (_, v) -> atom v) fields
  | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
  | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a -> atom a
  | Tir.EReuse (a, ty, args) ->
    (match ty with
     | Tir.TCon (clo, _) when Tir_names.is_clo_struct clo ->
       k (Tir_names.clo_drop_fn_name clo)
     | _ -> ());
    atom a;
    List.iter atom args
  | Tir.EAllocHole (tok, _, args, _) -> Option.iter atom tok; List.iter atom args
  | Tir.ESetField (o, _, v) -> atom o; atom v
  | Tir.ELet _ | Tir.ELetRec _ | Tir.ECase _ | Tir.ESeq _ -> ()

(** Collect all variable names free in an expression.  The parameters of a
    nested function count as free in it. *)
let rec free_vars : Tir.expr -> StringSet.t = function
  | Tir.ELet (v, rhs, body) ->
    StringSet.union (free_vars rhs) (StringSet.remove v.Tir.v_name (free_vars body))
  | Tir.ELetRec (fns, body) ->
    let names = StringSet.of_list (List.map (fun fd -> fd.Tir.fn_name) fns) in
    let fn_free = List.fold_left (fun s fd ->
        StringSet.union s (StringSet.diff (free_vars fd.Tir.fn_body) names)
      ) StringSet.empty fns in
    StringSet.union fn_free (StringSet.diff (free_vars body) names)
  | Tir.ECase (a, branches, default) ->
    let bf = List.fold_left (fun s b ->
        let bound = StringSet.of_list (List.map (fun v -> v.Tir.v_name) b.Tir.br_vars) in
        StringSet.union s (StringSet.diff (free_vars b.Tir.br_body) bound)
      ) (free_atom a) branches in
    Option.fold ~none:bf ~some:(fun d -> StringSet.union bf (free_vars d)) default
  | Tir.ESeq (e1, e2)        -> StringSet.union (free_vars e1) (free_vars e2)
  | leaf ->
    let s = ref StringSet.empty in
    iter_leaf_names (fun n -> s := StringSet.add n !s) leaf;
    !s

and free_atom (a : Tir.atom) : StringSet.t =
  let s = ref StringSet.empty in
  iter_atom_name (fun n -> s := StringSet.singleton n) a;
  !s

(* ── Free names of a whole body, in one walk ─────────────────────────────
   [free_vars] builds and unions a set at every node, so asking it again for
   each nested body, as [dce_expr] did at every [let], is quadratic in the
   length of a let chain.  A [names] table instead holds the names free in
   what has been walked so far; a binder's scope is walked with the bound
   name taken out ([under]), and the entry is put back as it was when the
   scope ends, so an outer variable of the same name is not lost. *)
type names = (string, unit) Hashtbl.t

let note (tbl : names) (n : string) = if not (Hashtbl.mem tbl n) then Hashtbl.add tbl n ()

(** [walk ()] under a binder of [n]: the names it adds to [tbl], but [n].
    Returns [walk]'s result and whether it referred to [n]. *)
let under (tbl : names) (n : string) (walk : unit -> 'a) : 'a * bool =
  let outer = Hashtbl.mem tbl n in
  if outer then Hashtbl.remove tbl n;
  let r = walk () in
  let used = Hashtbl.mem tbl n in
  if outer && not used then Hashtbl.add tbl n ()
  else if used && not outer then Hashtbl.remove tbl n;
  (r, used)

let rec under_all tbl (ns : string list) (walk : unit -> 'a) : 'a =
  match ns with
  | [] -> walk ()
  | n :: rest -> fst (under tbl n (fun () -> under_all tbl rest walk))

(** Add to [tbl] the names [free_vars e] holds. *)
let rec note_free (tbl : names) (e : Tir.expr) : unit =
  match e with
  | Tir.ELet (v, rhs, body) ->
    ignore (under tbl v.Tir.v_name (fun () -> note_free tbl body));
    note_free tbl rhs
  | Tir.ESeq (a, b) -> note_free tbl a; note_free tbl b
  | Tir.ECase (a, branches, default) ->
    iter_atom_name (note tbl) a;
    List.iter (fun (b : Tir.branch) ->
        under_all tbl (List.map (fun v -> v.Tir.v_name) b.Tir.br_vars)
          (fun () -> note_free tbl b.Tir.br_body)) branches;
    Option.iter (note_free tbl) default
  | Tir.ELetRec (fns, body) ->
    under_all tbl (List.map (fun fd -> fd.Tir.fn_name) fns) (fun () ->
        List.iter (fun fd -> note_free tbl fd.Tir.fn_body) fns;
        note_free tbl body)
  | leaf -> iter_leaf_names (note tbl) leaf

(** Collect all function names called from an expression.
    ECallPtr (indirect closure dispatch) is not tracked — post-Defun its targets
    are apply-functions already reachable via EApp from the closure constructor. *)
let rec called_fns : Tir.expr -> StringSet.t = function
  | Tir.EApp (f, _)         -> StringSet.singleton f.Tir.v_name
  | Tir.ELet (_, rhs, body) -> StringSet.union (called_fns rhs) (called_fns body)
  | Tir.ELetRec (fns, body) ->
    List.fold_left (fun s fd -> StringSet.union s (called_fns fd.Tir.fn_body))
      (called_fns body) fns
  | Tir.ECase (_, branches, default) ->
    let bf = List.fold_left (fun s b -> StringSet.union s (called_fns b.Tir.br_body))
               StringSet.empty branches in
    Option.fold ~none:bf ~some:(fun d -> StringSet.union bf (called_fns d)) default
  | Tir.ESeq (e1, e2)       -> StringSet.union (called_fns e1) (called_fns e2)
  | _                        -> StringSet.empty

(** Functions a [remote_ref_hashes("Mod", "fn")] call names by string, as
    [Mod.fn] and [fn] (the emitter's two lookups).  Nothing calls them, but the
    driver hashes every pre-opt function for that constant fold, so a prune
    BEFORE that point must keep them (see [Contract_pipeline]'s early DCE). *)
let remote_ref_targets_of_fns (fns : Tir.fn_def list) : string list =
  let acc = ref [] in
  let rec go = function
    | Tir.EApp ({ Tir.v_name = "remote_ref_hashes"; _ },
                [ Tir.ALit (March_ast.Ast.LitString md);
                  Tir.ALit (March_ast.Ast.LitString fn) ]) ->
      acc := (md ^ "." ^ fn) :: fn :: !acc
    | Tir.ELet (_, rhs, body) -> go rhs; go body
    | Tir.ELetRec (fns, body) ->
      List.iter (fun fd -> go fd.Tir.fn_body) fns; go body
    | Tir.ECase (_, branches, default) ->
      List.iter (fun b -> go b.Tir.br_body) branches; Option.iter go default
    | Tir.ESeq (e1, e2) -> go e1; go e2
    | _ -> ()
  in
  List.iter (fun fd -> go fd.Tir.fn_body) fns;
  !acc

let remote_ref_targets (m : Tir.tir_module) : string list =
  remote_ref_targets_of_fns m.Tir.tm_fns

(** Operational entry/root names preserved by top-level DCE.  [roots], when
    given, replaces them (with [tm_exports] still added): a REPL or shell
    fragment roots at its own entry only, not at every function named
    [main] or [*.main] that the program it was lowered with declares (a
    library's forge task modules each have one). *)
let rec root_names ?(extra_root = fun _ -> false) ?(fail_open = true) ?roots
    (m : Tir.tir_module) : string list =
  match roots with
  | Some rs -> List.sort_uniq String.compare (rs @ m.Tir.tm_exports)
  | None -> root_names_default ~extra_root ~fail_open m

and root_names_default ~extra_root ~fail_open (m : Tir.tir_module) : string list =
  let roots = ref StringSet.empty in
  let add name = roots := StringSet.add name !roots in
  let is_main_name name =
    name = "main"
    || let suffix = ".main" in
       let name_len = String.length name
       and suffix_len = String.length suffix in
       name_len >= suffix_len
       && String.sub name (name_len - suffix_len) suffix_len = suffix
  in
  List.iter
    (fun (fn : Tir.fn_def) ->
      if is_main_name fn.Tir.fn_name then add fn.Tir.fn_name;
      if fn.Tir.fn_name = Tir_names.setup_fn_name
         || fn.Tir.fn_name = Tir_names.setup_all_fn_name
         || Tir_names.is_migrate_fn_name fn.Tir.fn_name
      then add fn.Tir.fn_name)
    m.Tir.tm_fns;
  List.iter add m.Tir.tm_exports;
  List.iter (fun (name, _) -> add name) m.Tir.tm_tests;
  (* Caller-supplied roots, used ONLY when the module has no entry point of
     its own — see [prune_unreachable].  Applying them unconditionally is
     wrong: with a `main` present, reachability from `main` is exactly the
     right notion, and rooting the file's other functions resurrects code the
     program never runs.  Measured: doing so turned three previously clean
     programs into ceiling violations, all of them naming a stdlib module
     reached only from a user function that `main` never calls. *)
  if StringSet.is_empty !roots then
    List.iter
      (fun (fn : Tir.fn_def) ->
         if extra_root fn.Tir.fn_name then add fn.Tir.fn_name)
      m.Tir.tm_fns;
  (* Still nothing.  For CODEGEN, fail open and keep every function: emptying
     a library would be absurd.  For an ANALYSIS, [fail_open:false] says the
     opposite — a module with no entry point, no exports, no tests and no
     declarations of its own has no reachable code, so the honest answer is
     that it reaches nothing.  Failing open there does not make the analysis
     more conservative, it makes it wrong: the ceiling reported the whole
     prepended stdlib for a file containing a single `assert true`. *)
  if StringSet.is_empty !roots && fail_open then
    List.iter (fun (fn : Tir.fn_def) -> add fn.Tir.fn_name) m.Tir.tm_fns;
  StringSet.elements !roots

(* What each function refers to, kept between the optimiser's rounds
   ([Fn_memo]): the names free in its body that are functions of the module
   or dispatch sentinels.  An answer holds only while the module gains no
   function (one it did not know would be missing from it); [known_fns] is the
   set the kept answers were computed against. *)
let memo_refs : string list Fn_memo.t = Fn_memo.create ()
let known_fns : unit Fn_memo.t = Fn_memo.create ()

let module_refs (m : Tir.tir_module) : Tir.fn_def -> string list =
  let is_fn : string -> bool =
    if !Fn_memo.active
       && Hashtbl.length known_fns > 0
       && List.for_all (fun fd -> Hashtbl.mem known_fns fd.Tir.fn_name) m.Tir.tm_fns
    then Hashtbl.mem known_fns
    else if !Fn_memo.active then begin
      Hashtbl.reset memo_refs;
      Hashtbl.reset known_fns;
      List.iter (fun fd -> Hashtbl.replace known_fns fd.Tir.fn_name (fd, ())) m.Tir.tm_fns;
      Hashtbl.mem known_fns
    end
    else begin
      let t = Hashtbl.create 4096 in
      List.iter (fun fd -> Hashtbl.replace t fd.Tir.fn_name ()) m.Tir.tm_fns;
      Hashtbl.mem t
    end
  in
  Fn_memo.get memo_refs (fun fd ->
      let tbl : names = Hashtbl.create 64 in
      note_free tbl fd.Tir.fn_body;
      Hashtbl.fold (fun n () acc ->
          if is_fn n || Dispatch_registry.is_sentinel n then n :: acc else acc) tbl [])

(** Transitive reachability from entry points.
    Uses the free names of a body (not [called_fns]) so that closure apply-function
    pointers stored in EAlloc args are also treated as references. *)
let reachable_table ?(extra_root = fun _ -> false) ?(fail_open = true) ?roots
    (m : Tir.tir_module) : (string, unit) Hashtbl.t =
  let fn_map : (string, Tir.fn_def) Hashtbl.t = Hashtbl.create 4096 in
  List.iter (fun fd -> Hashtbl.add fn_map fd.Tir.fn_name fd) m.Tir.tm_fns;
  let refs = module_refs m in
  let visited : (string, unit) Hashtbl.t = Hashtbl.create 4096 in
  let queue = Queue.create () in
  List.iter (fun name -> Queue.push name queue) (root_names ~extra_root ~fail_open ?roots m);
  while not (Queue.is_empty queue) do
    let name = Queue.pop queue in
    if not (Hashtbl.mem visited name) then begin
      Hashtbl.replace visited name ();
      match Hashtbl.find_opt fn_map name with
      | None -> ()
      | Some fd ->
        List.iter (fun callee ->
            if Hashtbl.mem fn_map callee then Queue.push callee queue;
            (* Collision-dispatch sentinels ([Mono] → [Llvm_dispatch]) are not
               TIR functions, so nothing above follows them — but the
               module-qualified impl symbols they route to at LLVM time ARE
               real fn_defs that would otherwise look unreachable (nothing in
               the TIR call graph names them).  Follow the [Dispatch_registry]
               rows so those impl bodies survive to link.  Empty for any
               non-colliding program. *)
            if Dispatch_registry.is_sentinel callee then
              match Dispatch_registry.lookup callee with
              | Some rows -> List.iter (fun (_, sym) -> Queue.push sym queue) rows
              | None -> ())
          (refs fd)
    end
  done;
  visited

let reachable_fns ?extra_root ?fail_open ?roots (m : Tir.tir_module) : StringSet.t =
  Hashtbl.fold (fun n () s -> StringSet.add n s)
    (reachable_table ?extra_root ?fail_open ?roots m) StringSet.empty

(* A record or tuple literal whose fields are all scalars: allocating it
   touches nothing else, and releasing it releases nothing but its own cell. *)
let scalar_aggregate_literal (rhs : Tir.expr) : bool =
  let scalar_atom = function
    | Tir.ALit _ -> true
    | Tir.AVar w ->
      (match w.Tir.v_ty with
       | Tir.TInt | Tir.TFloat | Tir.TBool | Tir.TUnit -> true
       | _ -> false)
    | _ -> false
  in
  match rhs with
  | Tir.ERecord fields -> List.for_all (fun (_, a) -> scalar_atom a) fields
  | Tir.ETuple atoms -> List.for_all scalar_atom atoms
  | _ -> false

(* Whether removing dead bindings from [rhs] could leave a
   [scalar_aggregate_literal]: only its last expression can be what is left. *)
let rec ends_in_scalar_aggregate : Tir.expr -> bool = function
  | Tir.ELet (_, _, e) | Tir.ESeq (_, e) -> ends_in_scalar_aggregate e
  | e -> scalar_aggregate_literal e

(* [body] with every [ESeq (dec_rc v | free v, rest)] replaced by [rest]. *)
let rec strip_own_release (name : string) (e : Tir.expr) : Tir.expr =
  let is_own = function
    | Tir.EDecRC (Tir.AVar w) | Tir.EAtomicDecRC (Tir.AVar w) | Tir.EFree (Tir.AVar w) ->
      String.equal w.Tir.v_name name
    | _ -> false
  in
  match e with
  | Tir.ESeq (op, rest) when is_own op -> strip_own_release name rest
  | Tir.ESeq (a, b) -> Tir.ESeq (strip_own_release name a, strip_own_release name b)
  | Tir.ELet (x, rhs, body) ->
    Tir.ELet (x, strip_own_release name rhs, strip_own_release name body)
  | Tir.ECase (a, branches, default) ->
    Tir.ECase (a,
      List.map (fun b -> { b with Tir.br_body = strip_own_release name b.Tir.br_body }) branches,
      Option.map (strip_own_release name) default)
  | other -> other

(* [live]: on return, also holds the names free in the RESULT ([names]
   above), which is what tells an enclosing [let] whether its variable is
   still used. *)
let rec dce_into (live : names) ~impure_fns ~changed : Tir.expr -> Tir.expr = function
  | Tir.ELet (v, rhs, body) ->
    let body', used =
      under live v.Tir.v_name (fun () -> dce_into live ~impure_fns ~changed body) in
    (* A scalar-only record or tuple whose every field read has been folded
       away ([Cprop] P13) is kept alive only by its own release, which Perceus
       now places at scope end for nominal records too
       (specs/progress/2026-10-01-compiled-actor-and-nominal-record-leaks.md).
       An allocation whose only use is freeing itself is dead: drop the
       binding together with those releases.  Restricted to scalar fields
       because a heap field's release is a deep drop that must still run. *)
    let only_self_released rhs' =
      scalar_aggregate_literal rhs'
      && not (StringSet.mem v.Tir.v_name
                (free_vars (strip_own_release v.Tir.v_name body')))
    in
    if used && not (ends_in_scalar_aggregate rhs) then
      Tir.ELet (v, dce_into live ~impure_fns ~changed rhs, body')
    else begin
      (* The right-hand side may go, and its names with it: they join [live]
         only once it is known to stay. *)
      let own : names = Hashtbl.create 8 in
      let rhs' = dce_into own ~impure_fns ~changed rhs in
      let keep_rhs () = Hashtbl.iter (fun n () -> note live n) own in
      if used && only_self_released rhs' then begin
        changed := true; strip_own_release v.Tir.v_name body'
      end
      else if used then begin keep_rhs (); Tir.ELet (v, rhs', body') end
      else if Purity.is_pure_ext (Lazy.force impure_fns) rhs' then begin
        changed := true; body'
      end
      else begin changed := true; keep_rhs (); Tir.ESeq (rhs', body') end
    end
  | Tir.ECase (a, branches, default) ->
    iter_atom_name (note live) a;
    let branches = List.map (fun b ->
        let body = under_all live (List.map (fun v -> v.Tir.v_name) b.Tir.br_vars)
            (fun () -> dce_into live ~impure_fns ~changed b.Tir.br_body) in
        { b with Tir.br_body = body }) branches in
    Tir.ECase (a, branches, Option.map (dce_into live ~impure_fns ~changed) default)
  | Tir.ELetRec (fns, body) ->
    under_all live (List.map (fun fd -> fd.Tir.fn_name) fns) (fun () ->
        let fns = List.map (fun fd ->
            { fd with Tir.fn_body = dce_into live ~impure_fns ~changed fd.Tir.fn_body }) fns in
        Tir.ELetRec (fns, dce_into live ~impure_fns ~changed body))
  | Tir.ESeq (e1, e2) ->
    let e1 = dce_into live ~impure_fns ~changed e1 in
    Tir.ESeq (e1, dce_into live ~impure_fns ~changed e2)
  | leaf -> iter_leaf_names (note live) leaf; leaf

(** Remove top-level functions unreachable from the entry points (main /
    tm_exports / tm_tests / setup / migrate stubs).  This is a LINKABILITY
    requirement, not an optimization: the injected prelude/http stack references
    externs (e.g. [_http_fetch]) that are not always linked, so an unreachable
    function that mentions one produces "undefined symbols" at link time.  It
    must therefore run before LLVM emit EVEN when the optimizer is disabled
    (--no-opt).  Idempotent: filtering an already-pruned module is a no-op, so
    it is safe to call both here and (transitively via [run]) inside [Opt.run]. *)
(* [extra_root] names additional roots, and exists for ANALYSIS consumers that
   read the pruned module to decide what a program uses.

   When a module has no `main`, no setup/migrate, no exports and no tests, it
   has no roots, and [root_names] fails OPEN — every function is a root, so
   nothing is pruned. For codegen that is the only safe answer. For an
   analysis it is silently wrong, and [Cap_attrib] paid for it: a main-less
   file using no capability at all drew SEVENTEEN `--cap-strict` ceiling
   violations, one per stdlib module holding an unreachable capability use
   (`Check` uses IO.Clock, `Socket` uses IO.NetConnect, `Process` uses
   IO.Process, …). Attribution found no non-transparent caller for any of
   them — correctly, since nothing called them — and fell back to naming the
   stdlib module. Measured 2026-08-07: of 110 programs failing --cap-strict in
   a 312-program sweep, 86 had no `main`.

   The honest root set for such a module is its own declared functions: its
   API surface is what a caller can reach. That set cannot be recovered from
   TIR names — [Lower] strips the entry file-module's prefix from its own
   declarations, and the PRELUDE's functions (`println`, `panic`, `debug`, …)
   are unprefixed too, so "no dot in the name" selects both. Verified: rooting
   every unprefixed function still charged the entry module IO.Console,
   IO.FileWrite and IO.NetConnect for a file whose only declaration was
   `fn helper(x) = x + 1`.

   So the caller supplies the predicate. bin/main.ml builds it from the
   DESUGARED AST, where a declaration's span still says which file it came
   from — the same stdlib-span filter [own_caps_of_this_module] uses. *)
let prune_unreachable ?(extra_root = fun _ -> false) ?(fail_open = true) ?roots
    (m : Tir.tir_module) : Tir.tir_module =
  let reachable = reachable_table ~extra_root ~fail_open ?roots m in
  let fns = List.filter
      (fun fd -> Hashtbl.mem reachable fd.Tir.fn_name) m.Tir.tm_fns in
  { m with Tir.tm_fns = fns }

(* Whether a function has a binding to remove depends on its body alone (an
   unused one always goes, or becomes an [ESeq]); [impure_fns] only decides
   what is left of it. *)
let settled : unit Fn_memo.t = Fn_memo.create ()

let run ~changed (m : Tir.tir_module) : Tir.tir_module =
  (* Step 1: remove dead let bindings within function bodies.
     Compute the transitive set of impure top-level functions first so we never
     drop a binding whose RHS calls (directly or indirectly) an impure builtin
     — e.g. [let _ = System.put_env(k, v)], which performs a [setenv]. *)
  let impure_fns = lazy (Purity.impure_fns_of_module m) in
  let m1 = Reuse_probe.with_map_facts (fun fd -> Reuse_probe.per_name fd (fun n ->
      if Purity.StringSet.mem n (Lazy.force impure_fns)
      || Purity.StringSet.mem (Tir_names.strip_specialization_suffix n) (Lazy.force impure_fns)
      then [ Reuse_probe.S "i" ] else [])) @@ fun () ->
    Fn_memo.map_fns settled ~changed (fun ~changed fd ->
      { fd with Tir.fn_body =
                  dce_into (Hashtbl.create 64) ~impure_fns ~changed fd.Tir.fn_body }) m in
  (* Step 2: remove unreachable top-level functions *)
  let m2 = prune_unreachable m1 in
  if List.compare_lengths m2.Tir.tm_fns m1.Tir.tm_fns < 0 then changed := true;
  m2
