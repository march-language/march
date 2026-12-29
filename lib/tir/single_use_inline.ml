(** Single-use, impure-body inlining pass.

    Relocates a top-level function's body to its single call site — the
    complement of [Inline], which only handles syntactically *pure*
    candidates. Scope:
    - Impure-only: candidacy is gated on
      [not (Purity.is_pure fn.Tir.fn_body)] below. A syntactically pure
      function stays [Inline]'s responsibility (it can be duplicated freely
      across several call sites, so it doesn't need this pass's
      single-reference restriction). This pass exists because an impure body
      may only ever be relocated, never duplicated: duplicating it would
      duplicate its observable side effects, so it is only sound when there
      is exactly one call site to move it to.
    - Exhaustive reference counting: the eligibility test is "exactly one
      *total* free top-level reference in the whole artifact, and that
      occurrence is an arity-correct direct [EApp]". [mentions]
      below must visit every atom position in every body with no gaps —
      that's why [ADefRef], closure-stored atoms, [ECallPtr] targets, etc.
      all count via [NonDirect] rather than being skipped. A future new
      [Tir.expr]/[Tir.atom] constructor MUST be added to these scan
      functions too, or a real (uncounted) second reference would make the
      function wrongly look single-use.
    - This pass never deletes a function definition: [run] below rebuilds
      [tm_fns] with every [fn_def] intact and only rewrites [fn_body] at call
      sites, leaving deletion to DCE's independent reachability analysis.
      That is why an under-count in the reference scan above degrades to a
      *code-size* hazard rather than a soundness one: the original
      definition survives, so a missed second caller still reaches a whole,
      correct copy of the body — it just also gets a duplicate relocated
      into the (wrongly-believed) sole call site. Each dynamic call still
      executes exactly one copy of the body; nothing dangles and no
      side effect fires an extra time. This is the main reason the pass is
      forgiving of its own edge cases — but it is not a license to be sloppy
      in the scan, since silent code bloat is still a real defect.
    - Post-Perceus, "impure" is a very wide net. [Purity.is_pure] (used
      unparameterized here, i.e. with no known-impure user functions) treats
      any body containing [EIncRC]/[EDecRC]/[EFree]/[EReuse]/atomic-RC or an
      [ECallPtr] as impure — see `lib/tir/purity.ml`. Because this pass runs
      inside [Opt.run] strictly after Perceus (see below), essentially every
      non-trivial function body already carries RC ops by construction, so
      almost every candidate is "impure" in this sense and falls to this
      pass rather than to [Inline.run] (which requires purity). In practice
      this pass, not [Inline.run], does most of the single-call-site
      inlining once Perceus has run — despite the "impure-only" framing
      above sounding like a narrow carve-out. Keep that in mind when judging
      the blast radius of a change here: it is not a rarely-hit corner case.
    - Perceus must already have run. Ownership operations ([EIncRC],
      [EDecRC], [EFree], [EReuse], the atomic RC variants) are relocated
      verbatim, in their original order, alongside the body they annotate —
      soundness depends on those ops already being explicit in the TIR by
      the time this pass runs. Nothing here asserts that; the ordering is
      enforced only by [Opt.named_passes] running after
      [March_tir.Perceus.perceus] in the driver (see `bin/main.ml`, and the
      pass-order comment atop `lib/tir/opt.ml`). If that invocation order
      is ever changed — e.g. `Opt.run` moved ahead of `Perceus.perceus`, or
      a caller runs `Opt.run` standalone on pre-Perceus TIR — this pass
      would silently relocate a pre-RC body as if it carried real RC ops,
      miscompiling with no error at any stage. There is no cheap way to
      assert this locally (the pass has no reliable, zero-cost signal that
      RC insertion has or hasn't happened yet), so watch this ordering by
      hand when touching the pass list. *)

module SSet = Set.Make (String)

type occurrence =
  | DirectCall of { arity : int }
  | NonDirect

type summary = {
  mutable count : int;
  mutable sole : occurrence option;
}

let rewrite_expr ~changed candidates candidate_free_names resolve_name ~bound =
  let try_inline_call ~bound ~args ~call candidate_name =
    match Hashtbl.find_opt candidates candidate_name with
    | None -> call
    | Some fn ->
      let free_names =
        Option.value ~default:SSet.empty
          (Hashtbl.find_opt candidate_free_names candidate_name)
      in
      (* TIR uses names, rather than distinct local/global identifiers,
         for [AVar]. Inserting a callee free name beneath an equal
         caller-local binder would therefore capture it. Renaming only
         the callee's bound variables cannot repair that provenance
         loss, so conservatively retain this one call when scopes
         collide. This keeps the rejection local to the one-use pass
         instead of alpha-renaming unrelated caller bindings.

         WHY A *LEXICAL* [bound] IS SUFFICIENT, EVEN THOUGH THE THING IT
         DEFENDS AGAINST IS NOT LEXICAL.  Codegen's shadowing map,
         [Llvm_ctx.ctx.var_slot], is FLAT PER FUNCTION: cleared at entry
         and snapshotted/restored only across [ECase] branches, never at
         an [ELet]/[ESeq] scope end.  So a caller binder in an EARLIER
         [ESeq] component is "dead" lexically (absent from [bound]) yet
         still live in [var_slot] when the relocated body is emitted, and
         a callee free [AVar] naming a global would then load that stale
         local instead.  This was reproduced synthetically (hand-built
         TIR: a body returning global [G] returned the caller's local 7
         instead of 41), so the hazard is real in principle.

         It is nevertheless unreachable from March source today, and the
         block rests on three separate invariants — instrumenting this
         pass over 73 programs found 10,941 inlines, 1,221 distinct names
         in such dead scopes, and ZERO plain user-chosen ones among them:
           (a) [Inline.alpha_rename] freshens every binder it relocates to
               "name_i<N>" (checked unique), so anything an inline drops
               into a dead scope can never equal a global's name;
           (b) [llvm_case] snapshots/restores [var_slot] per branch, so
               branch binders — the one place plain user names survive
               post-Perceus, as "let f = inc_rc $fN; $fN" — stay contained;
           (c) [Beta_adt], the only pass that could lift such a branch
               binder OUT of its [ECase], runs PRE-Perceus, where the
               binder is still a plain copy that Cprop/Dce erase.
         Break any of those and this becomes live.  In particular, moving
         [Beta_adt] into [Opt.named_passes] (or adding any post-Perceus
         case-of-known-constructor reduction) would start depositing
         plain, RC-carrying user names into [ELet]-RHS dead scopes.

         For scale: [Inline.run] has NO capture guard at all — it relies
         purely on [alpha_rename] — so this guard is already strictly
         stronger than the pipeline's general inliner. *)
      if not (SSet.is_empty (SSet.inter bound free_names)) then call
      else
        match Inline.expand_call fn args with
        | None -> call
        | Some inlined ->
          changed := true;
          inlined
  in
  let rec rewrite ~bound = function
    | Tir.EApp (callee, args) as call ->
      if SSet.mem callee.Tir.v_name bound then call
      else
        (match resolve_name callee.Tir.v_name with
         | [candidate_name] ->
           try_inline_call ~bound ~args ~call candidate_name
         | [] | _ :: _ :: _ -> call)
    | Tir.ELet (var, rhs, body) ->
      Tir.ELet
        (var, rewrite ~bound rhs,
         rewrite ~bound:(SSet.add var.Tir.v_name bound) body)
    | Tir.ELetRec (fns, body) ->
      let bound =
        List.fold_left
          (fun names fn -> SSet.add fn.Tir.fn_name names)
          bound fns
      in
      Tir.ELetRec
        (List.map
           (fun fn ->
             let fn_bound =
               List.fold_left
                 (fun names param -> SSet.add param.Tir.v_name names)
                 bound fn.Tir.fn_params
             in
             { fn with Tir.fn_body = rewrite ~bound:fn_bound fn.Tir.fn_body })
           fns,
         rewrite ~bound body)
    | Tir.ECase (atom, branches, default) ->
      Tir.ECase
        (atom,
         List.map
           (fun branch ->
             let branch_bound =
               List.fold_left
                 (fun names var -> SSet.add var.Tir.v_name names)
                 bound branch.Tir.br_vars
             in
             { branch with
               Tir.br_body = rewrite ~bound:branch_bound branch.Tir.br_body })
           branches,
         Option.map (rewrite ~bound) default)
    | Tir.ESeq (first, second) ->
      Tir.ESeq (rewrite ~bound first, rewrite ~bound second)
    | other -> other
  in
  rewrite ~bound

(** One free reference in a body, before the name is resolved against the
    module. *)
type mention =
  | Call of { name : string; arity : int }  (* the callee of a direct [EApp] *)
  | Value of string                         (* any other [AVar] *)
  | Def of string                           (* an [ADefRef] *)

(** Every free reference in [fn], once per occurrence.  This is a fact of the
    function alone, so it is kept between the optimiser's rounds
    ([memo_mentions]); what the names resolve to, and how often each function
    is referred to, is worked out from these lists every round. *)
let mentions (fn : Tir.fn_def) : mention list =
  let acc = ref [] in
  let record m = acc := m :: !acc in
  let scan_atom ~bound = function
    | Tir.AVar var when not (SSet.mem var.Tir.v_name bound) ->
      record (Value var.Tir.v_name)
    (* Kept apart from [Value]: it counts as a reference (so the single-use
       COUNT stays correct) but is NOT one of the names [free_names_of] gives
       the capture guard.  That is safe, not an oversight: [ADefRef] is
       emitted at exactly one site, llvm_emit.ml's ("ptr", "@" ^ llvm_name
       (mangle_extern …)) arm, unconditionally and with no [var_slot]
       consultation — capture can only happen through the var_slot-sensitive
       [AVar] paths.  (For belt and braces, [Inline.alpha_rename] also folds
       ADefRef names into its used-name set, so freshening can never mint a
       local equal to an ADefRef target.) *)
    | Tir.ADefRef def -> record (Def def.Tir.did_name)
    | Tir.AVar _ | Tir.ALit _ -> ()
  in
  let rec scan_expr ~bound = function
    | Tir.EAtom atom -> scan_atom ~bound atom
    | Tir.EApp (callee, args) ->
      if not (SSet.mem callee.Tir.v_name bound) then
        record (Call { name = callee.Tir.v_name; arity = List.length args });
      List.iter (scan_atom ~bound) args
    | Tir.ECallPtr (callee, args) ->
      scan_atom ~bound callee;
      List.iter (scan_atom ~bound) args
    | Tir.ELet (var, rhs, body) ->
      scan_expr ~bound rhs;
      scan_expr ~bound:(SSet.add var.Tir.v_name bound) body
    | Tir.ELetRec (fns, body) ->
      let recursive_bound =
        List.fold_left
          (fun names fn -> SSet.add fn.Tir.fn_name names)
          bound fns
      in
      List.iter
        (fun fn ->
          let fn_bound =
            List.fold_left
              (fun names param -> SSet.add param.Tir.v_name names)
              recursive_bound fn.Tir.fn_params
          in
          scan_expr ~bound:fn_bound fn.Tir.fn_body)
        fns;
      scan_expr ~bound:recursive_bound body
    | Tir.ECase (atom, branches, default) ->
      scan_atom ~bound atom;
      List.iter
        (fun branch ->
          let branch_bound =
            List.fold_left
              (fun names var -> SSet.add var.Tir.v_name names)
              bound branch.Tir.br_vars
          in
          scan_expr ~bound:branch_bound branch.Tir.br_body)
        branches;
      Option.iter (scan_expr ~bound) default
    | Tir.ETuple atoms
    | Tir.EAlloc (_, atoms)
    | Tir.EStackAlloc (_, atoms) ->
      List.iter (scan_atom ~bound) atoms
    | Tir.ERecord fields ->
      List.iter (fun (_, atom) -> scan_atom ~bound atom) fields
    | Tir.EField (atom, _) -> scan_atom ~bound atom
    | Tir.EUpdate (atom, fields) ->
      scan_atom ~bound atom;
      List.iter (fun (_, value) -> scan_atom ~bound value) fields
    | Tir.EFree atom
    | Tir.EIncRC atom
    | Tir.EDecRC atom
    | Tir.EAtomicIncRC atom
    | Tir.EAtomicDecRC atom -> scan_atom ~bound atom
    | Tir.EReuse (reuse, _, args) ->
      scan_atom ~bound reuse;
      List.iter (scan_atom ~bound) args
    | Tir.EAllocHole (tok, _, args, _) ->
      Option.iter (scan_atom ~bound) tok;
      List.iter (scan_atom ~bound) args
    | Tir.ESetField (o, _, v) ->
      scan_atom ~bound o;
      scan_atom ~bound v
    | Tir.ESeq (first, second) ->
      scan_expr ~bound first;
      scan_expr ~bound second
  in
  let bound =
    SSet.of_list (List.map (fun param -> param.Tir.v_name) fn.Tir.fn_params) in
  scan_expr ~bound fn.Tir.fn_body;
  !acc

let memo_mentions : mention list Fn_memo.t = Fn_memo.create ()
let mentions_of = Fn_memo.get memo_mentions mentions

(** The free variables and callees of [fn], for the capture guard. *)
let free_names_of (fn : Tir.fn_def) : SSet.t =
  List.fold_left
    (fun names -> function
      | Call { name; _ } | Value name -> SSet.add name names
      | Def _ -> names)
    SSet.empty (mentions_of fn)

let run ~changed (module_ : Tir.tir_module) : Tir.tir_module =
  let summaries : (string, summary) Hashtbl.t = Hashtbl.create 4096 in
  List.iter
    (fun fn -> Hashtbl.replace summaries fn.Tir.fn_name { count = 0; sole = None })
    module_.Tir.tm_fns;
  let extern_names : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  List.iter
    (fun extern_ -> Hashtbl.replace extern_names extern_.Tir.ed_march_name ())
    module_.Tir.tm_externs;
  let aliases : (string, SSet.t) Hashtbl.t = Hashtbl.create 4096 in
  List.iter
    (fun fn ->
      match String.rindex_opt fn.Tir.fn_name '.' with
      | Some dot when not (Tir_names.is_iface_mangled fn.Tir.fn_name) ->
        let bare =
          String.sub fn.Tir.fn_name (dot + 1)
            (String.length fn.Tir.fn_name - dot - 1)
        in
        let targets =
          Option.value ~default:SSet.empty (Hashtbl.find_opt aliases bare)
        in
        Hashtbl.replace aliases bare (SSet.add fn.Tir.fn_name targets)
      | Some _ | None -> ())
    module_.Tir.tm_fns;
  let resolve_name name =
    if Hashtbl.mem extern_names name then []
    else if Hashtbl.mem summaries name then [name]
    else
      match Hashtbl.find_opt aliases name with
      | Some targets -> SSet.elements targets
      | None -> []
  in
  let record name occurrence =
    match Hashtbl.find_opt summaries name with
    | None -> ()
    | Some summary ->
      summary.count <- summary.count + 1;
      summary.sole <-
        if summary.count = 1 then Some occurrence else None
  in
  let record_resolved occurrence targets =
    match targets with
    | [] -> ()
    | [target] -> record target occurrence
    | targets -> List.iter (fun target -> record target NonDirect) targets
  in
  List.iter
    (fun fn ->
      List.iter
        (function
          | Call { name; arity } ->
            record_resolved (DirectCall { arity }) (resolve_name name);
            if Dispatch_registry.is_sentinel name then
              (match Dispatch_registry.lookup name with
               | Some rows ->
                 List.iter
                   (fun (_, target) ->
                     record_resolved NonDirect (resolve_name target))
                   rows
               | None -> ())
          | Value name -> record_resolved NonDirect (resolve_name name)
          | Def name -> record name NonDirect)
        (mentions_of fn))
    module_.Tir.tm_fns;
  let roots = SSet.of_list (Dce.root_names module_) in
  (* Every condition but the last, which needs the call graph. *)
  let single_use =
    List.filter
      (fun fn ->
        let summary = Hashtbl.find summaries fn.Tir.fn_name in
        (match summary.sole with
         | Some (DirectCall { arity }) ->
           summary.count = 1 && arity = List.length fn.Tir.fn_params
         | Some NonDirect | None -> false)
        && not (SSet.mem fn.Tir.fn_name roots)
        && not (Inline.never_inline fn.Tir.fn_name)
        && Inline.is_small fn
        && not (Inline.has_pure_body fn))
      module_.Tir.tm_fns
  in
  let recursive =
    if single_use = [] then SSet.empty
    else begin
      let successors : (string, SSet.t) Hashtbl.t = Hashtbl.create 4096 in
      List.iter
        (fun fn ->
          (* By name, not by definition: two functions of one name are one
             node. *)
          let before =
            Option.value ~default:SSet.empty
              (Hashtbl.find_opt successors fn.Tir.fn_name) in
          Hashtbl.replace successors fn.Tir.fn_name
            (List.fold_left
               (fun targets -> function
                 | Call { name; _ } ->
                   List.fold_left (fun t n -> SSet.add n t) targets
                     (resolve_name name)
                 | Value _ | Def _ -> targets)
               before (mentions_of fn)))
        module_.Tir.tm_fns;
      Inline.recursive_names_in_graph successors
    end
  in
  let candidates : (string, Tir.fn_def) Hashtbl.t = Hashtbl.create 256 in
  let free_names : (string, SSet.t) Hashtbl.t = Hashtbl.create 256 in
  List.iter
    (fun fn ->
      if not (SSet.mem fn.Tir.fn_name recursive) then begin
        Hashtbl.add candidates fn.Tir.fn_name fn;
        Hashtbl.replace free_names fn.Tir.fn_name (free_names_of fn)
      end)
    single_use;
  (* [rewrite_expr] touches nothing but calls of a candidate, so a function
     that makes none is returned as it is. *)
  let calls_candidate fn =
    List.exists
      (function
        | Call { name; _ } ->
          (match resolve_name name with
           | [target] -> Hashtbl.mem candidates target
           | [] | _ :: _ :: _ -> false)
        | Value _ | Def _ -> false)
      (mentions_of fn)
  in
  let one (fn : Tir.fn_def) =
    Reuse_probe.fn_ "rewrite" ~facts:(fun () ->
        Reuse_probe.S (string_of_int (Option.value ~default:0 (Hashtbl.find_opt Inline.host_counters fn.Tir.fn_name)))
        :: Reuse_probe.per_name fn (fun n ->
            List.concat_map (fun t -> match Hashtbl.find_opt candidates t with
                | Some g -> [ Reuse_probe.N t; Reuse_probe.F g ] | None -> []) (resolve_name n))) (fun fn ->
    if Hashtbl.length candidates = 0 || not (calls_candidate fn) then fn
    else
      Inline.with_host fn @@ fun () ->
      let bound =
        SSet.of_list
          (List.map (fun param -> param.Tir.v_name) fn.Tir.fn_params)
      in
      let c = ref false in
      let body =
        rewrite_expr ~changed:c candidates free_names resolve_name
          ~bound fn.Tir.fn_body in
      if !c then (changed := true; { fn with Tir.fn_body = body }) else fn) fn
  in
  { module_ with Tir.tm_fns = List.map one module_.Tir.tm_fns }
