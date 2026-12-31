(** LLVM emission: [emit_case] — ECase → switch + branch blocks + merge, with
    the newtype/niche/boxed representation strategies (mirroring
    [Repr.repr_of_ty]'s three cases) plus the immediate-literal (atom/int/
    bool/string/float) switch-chain fallbacks for scrutinees that carry no
    heap header.

    Wave 3 Task 5 (chunk 2) split: moved verbatim out of [llvm_emit.ml] —
    same discipline as [Llvm_ctx]/[Llvm_eq]/[Llvm_data].  [emit_case] was
    mutually recursive with [emit_expr] (via [and]) in the original file:
    branch/default bodies are themselves [Tir.expr] and recurse back into
    the top-level expression emitter, which stays in [llvm_emit.ml] (the
    brief keeps the giant [emit_expr] match there).  The standard OCaml
    de-cycling move: [emit_expr] — and, similarly, [emit_atom] (used once,
    for the scrutinee atom) — are passed in as labeled callback parameters
    instead of being called by bare mutual-recursion.  [llvm_emit.ml] passes
    its own [emit_expr]/[emit_atom] at the single call site (the ECase match
    arm), so behavior is unchanged: same functions, same call graph, just
    threaded explicitly across the module boundary rather than implicitly
    via [and]. *)

(** Does this case arm DIVERGE — i.e. can control never actually arrive at the
    arm's merge block through it?

    Both merge paths below ([Kind.Niche]'s and the general boxed one) may
    unbox-and-free the ptr they merged, but only when EVERY arm reaching the
    merge produced a "double" pre-coercion — the proof that the ptr is a
    march_float_box this emit_case's own coerce allocated.  A
    match-compilation fallback default ([Lower_state.nonexhaustive_panic],
    `panic_("non-exhaustive pattern match")`) is emitted as an ordinary arm:
    it calls @march_panic_ext, declared to return ptr, and stores that ptr
    like any other arm.  Its "ptr" spoiled the proof for EVERY match on a
    boxed ADT whose arms are Floats — the `match opt do Some(x) -> x;
    None -> 1.0 end` shape — so the freshly allocated box was handed to the
    caller as an opaque live ptr and never freed.

    Precision matters in one direction only: a FALSE positive here would
    unbox-and-free a ptr some other arm legitimately produced, i.e. a
    use-after-free.  So this recognises exactly the primitives that call
    @march_panic / @march_panic_ext and never return to their caller
    (march_panic aborts, or longjmps to the test runner under
    march_test_in_test) — the same four names llvm_emit's [is_known_fn] table
    lists.  A user-written `panic("…")` routed through a March prelude wrapper
    is NOT recognised (its callee is an ordinary March fn) and keeps the
    pre-existing leak: the safe direction. *)
let rec arm_diverges (e : Tir.expr) : bool =
  match e with
  | Tir.EApp (f, _) ->
    (match f.Tir.v_name with
     | "panic" | "panic_" | "todo_" | "unreachable_" -> true
     | _ -> false)
  | Tir.ESeq (_, e2) | Tir.ELet (_, _, e2) -> arm_diverges e2
  | _ -> false

(** Finish a case/match join whose result slot is a `ptr`.

    Every arm stores through [Llvm_ctx.coerce ... "ptr"], so when all arms that
    reach the merge shared ONE pre-coercion LLVM type that is not itself "ptr",
    the pointer just loaded is a box allocated by this [emit_case]'s own
    coerce-to-ptr calls: never escaped, never aliased, never read by anyone
    else.  Nobody downstream owns it — the arm types are what the caller sees,
    and for both boxable types below [Rc_types.needs_rc] is false for that
    type, so Perceus emits no drop.  This merge is therefore the only place
    that can release it, and must:

    - "double" → a [march_alloc_float] cell (float-boxing Stage 2).  Leaking it
      cost one cell per evaluation
      (specs/progress/2026-08-22-erased-slot-ownership-leaks.md).
    - an unboxed small aggregate's struct type → a [march_alloc] cell built by
      [Llvm_ctx.coerce]'s inline-aggregate boxing arm (Milestone 3).  Same
      leak, same shape: a `Pair(Float, Float)` built inside an `if` leaked one
      cell per construction, 5 001 live objects over 5 000 iterations
      (specs/progress/2026-09-04-unboxed-aggregate-branch-join-leak.md).

    Both frees are [march_decrc_local], which is a SHALLOW free — it does not
    walk the cell's fields.  That matters for the aggregate box: its fields are
    raw scalars ([Repr.is_scalar_field] admits only Int/Float/Bool), so a
    field-walking free would sniff a raw double's bits with IS_HEAP_PTR and
    recurse into garbage.  Unbox BEFORE the release, so the loads read a live
    cell.

    Any other mix of arm types — including plain "ptr" arms, whose value came
    from somewhere else and is owned by someone else — hands the loaded pointer
    back untouched, exactly as before. *)
let finish_ptr_merge ctx ~arm_tys ~loaded =
  match arm_tys with
  | [] -> ("ptr", loaded)
  | t0 :: rest when List.for_all (fun t -> t = t0) rest ->
    if t0 = "double" then begin
      let d = Llvm_ctx.fresh ctx "case_rd" in
      Llvm_ctx.emit ctx
        (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" d loaded);
      Llvm_ctx.emit ctx (Printf.sprintf "call void @march_decrc_local(ptr %s)" loaded);
      ("double", d)
    end else if Kind.unboxed_of_llvm_ty ctx.Llvm_ctx.k_table t0 <> None then begin
      let v = Llvm_ctx.coerce ctx "ptr" loaded t0 in
      Llvm_ctx.emit ctx (Printf.sprintf "call void @march_decrc_local(ptr %s)" loaded);
      (t0, v)
    end else ("ptr", loaded)
  | _ -> ("ptr", loaded)

(** The unboxed aggregate struct type every arm of a join provably returns, if
    any.  Used to type a case's result slot as that struct instead of `ptr`, so
    a small scalar aggregate built in the arms of an `if`/`match` never gets a
    heap cell (boxed on the way into the slot, unboxed and freed again by
    [finish_ptr_merge]).  Measured: 50M branch-built `P2(Int, Int)`s took
    1.57s with the box against 0.10s without it
    (specs/progress/2026-09-30-unbox-aware-case-join-slot.md).

    The slot's [alloca] is emitted before any arm, so this is a PREDICTION
    made from the TIR alone.  It is deliberately narrow: an arm counts only if
    its tail, through [ELet]/[ESeq], is an [EAlloc] of a type [Kind.repr_of]
    classifies [Unboxed] (exactly the test [Llvm_emit_alloc.emit_alloc_ctor]
    makes before returning that struct), or a nested [ECase] whose own arms
    all predict the same type (such a case returns the struct itself, from
    this slot or from [finish_ptr_merge]).  Arms that cannot reach the merge
    ([arm_diverges]) are ignored, as in [finish_ptr_merge]; at least one arm
    must reach it.  Anything else (a call, a variable, a reuse, a generic
    payload, a closure field) answers [None] and keeps the `ptr` slot.

    The same prediction types the slot `i64` when every reaching arm's tail
    is syntactically an Int/Bool scalar: an Int/Bool literal, a variable of
    that type, or an [EApp] of a builtin or top-level function returning
    one.  That keeps a scalar join out of the tag/untag round trip -- which
    matters beyond the saved instructions: under lazy normalisation
    ([Llvm_ctx.emit_wrap_int63]) `fib(n-1) + fib(n-2)` must reach `ret`
    bare for LLVM's accumulator TRE to fire, and a `ptr` slot would put a
    sign-truncating shift pair in between.  A wrong i64 prediction is
    still well-typed: the store coerces through the conditional untag.

    And `double` when every reaching arm's tail is syntactically a Float: a
    Float literal, a Float variable, `+. -. *. /.` (or an overloaded
    operator on a Float operand), or a call of a builtin or top-level
    function returning Float.  Without it a Float-valued `if` paid a
    [march_alloc_float] in each arm and an unbox plus [march_decrc_local]
    at the merge, a malloc and a free per evaluation
    (specs/progress/2026-11-12-float-valued-case-join-slot.md).  A wrong
    `double` prediction is also well-typed, and no worse for ownership than
    the `ptr` slot was: an arm that turns out to hold a boxed Float is
    unboxed by the store and its box stays with whoever owned it, which is
    what the mixed-arm `ptr` merge did with it too.

    Safety if the prediction were ever wrong: every store goes through
    [Llvm_ctx.coerce] to the struct type, whose ptr->struct arm unboxes a
    boxed cell of that same type, so a mismatch is still well-typed IR. *)
let rec predicted_unboxed_join ctx (bodies : Tir.expr list) : string option =
  let reaching = List.filter (fun b -> not (arm_diverges b)) bodies in
  match List.map (predicted_unboxed_tail ctx) reaching with
  | [] -> None
  | Some t0 :: rest when List.for_all (fun t -> t = Some t0) rest -> Some t0
  | _ -> None

and predicted_unboxed_tail ctx (e : Tir.expr) : string option =
  match e with
  | Tir.EAlloc (Tir.TCon (ctor, _), _) ->
    let type_name = match String.rindex_opt ctor '.' with
      | Some i -> String.sub ctor 0 i
      | None -> ctor
    in
    (match Kind.repr_of ctx.Llvm_ctx.k_table (Tir.TCon (type_name, [])) with
     | Kind.Unboxed _ -> Some (Llvm_ctx.llvm_ty ctx (Tir.TCon (type_name, [])))
     | _ -> None)
  | Tir.ELet (_, _, b) | Tir.ESeq (_, b) -> predicted_unboxed_tail ctx b
  | Tir.ECase (_, brs, d) ->
    predicted_unboxed_join ctx
      (List.map (fun (br : Tir.branch) -> br.Tir.br_body) brs
       @ Option.to_list d)
  | Tir.EAtom (Tir.ALit (March_ast.Ast.LitInt _ | March_ast.Ast.LitBool _)) ->
    Some "i64"
  | Tir.EAtom (Tir.ALit (March_ast.Ast.LitFloat _)) -> Some "double"
  | Tir.EAtom (Tir.AVar v) -> scalar_reg_ty v.Tir.v_ty
  (* A field of a statically known record shape: [Llvm_emit_data.emit_field]
     loads it at the field's own type, so a Float field is a double.  The
     dynamic-shape and TVar-field paths return a generic slot ([ptr]); both
     have no known record fields or a TVar field type, so they stay [None]. *)
  | Tir.EField (Tir.AVar v, field_name)
    when not (Tir_names.is_fv_field field_name)
         && Llvm_data.get_record_fields ctx v.Tir.v_ty <> [] ->
    scalar_reg_ty (snd (Llvm_data.field_index_for ctx v.Tir.v_ty field_name))
  (* The overloaded arithmetic operators carry no useful return type in
     [v_ty] (they are Int-or-Float); the operand says which.  A comparison
     or boolean connective is a Bool whatever its operands. *)
  | Tir.EApp (f, a :: _)
    when List.mem f.Tir.v_name ["+"; "-"; "*"; "/"; "%"] ->
    (match a with
     | Tir.ALit (March_ast.Ast.LitInt _) -> Some "i64"
     | Tir.AVar v when v.Tir.v_ty = Tir.TInt -> Some "i64"
     | Tir.ALit (March_ast.Ast.LitFloat _) -> Some "double"
     | Tir.AVar v when v.Tir.v_ty = Tir.TFloat -> Some "double"
     | _ -> None)
  | Tir.EApp (f, _) when List.mem f.Tir.v_name ["+."; "-."; "*."; "/."] ->
    Some "double"
  | Tir.EApp (f, _)
    when List.mem f.Tir.v_name ["=="; "!="; "<"; "<="; ">"; ">="; "&&"; "||"] ->
    Some "i64"
  | Tir.EApp (f, _)
    when (Llvm_builtins.is_builtin_fn f.Tir.v_name
          || Hashtbl.mem ctx.Llvm_ctx.top_fns f.Tir.v_name)
      && not (Hashtbl.mem ctx.Llvm_ctx.var_slot
                (Llvm_ctx.llvm_name f.Tir.v_name)) ->
    (match f.Tir.v_ty with
     | Tir.TFn (_, r) -> scalar_reg_ty r
     | _ -> None)
  | _ -> None

(** The register type of a TIR type that is a bare scalar: `i64` for
    Int/Bool, `double` for Float. *)
and scalar_reg_ty (t : Tir.ty) : string option =
  match t with
  | Tir.TInt | Tir.TBool -> Some "i64"
  | Tir.TFloat -> Some "double"
  | _ -> None

let emit_case ~emit_expr ~emit_atom ctx scrut_atom branches default_opt =
  let (scrut_ty, scrut_val) = emit_atom ctx scrut_atom in
  let scrut_tir_ty_init =
    match scrut_atom with Tir.AVar v -> v.Tir.v_ty | _ -> Tir.TUnit
  in
  (* Recover a niche match when the scrutinee type is unresolved.  A scrutinee
     typed [TVar "_"] (e.g. a lazily-loaded module body whose expression types
     were never inferred) makes [repr_of_ty] return [Boxed], which lowers the
     match with the heap-tag strategy (load a ctor tag at [scrut+8]).  For a
     niche-encoded type (Option-shaped) the value is a tagged scalar or null —
     not a heap cell — so that load segfaults.  If the branch constructors name
     a niche-shaped type, use the niche strategy with [tagged=false] so the
     payload is taken verbatim; the erased-i64 convention then conditionally
     untags it at its concrete use sites.  The generated niche code is identical
     for every niche type at [tagged=false], so we only need to know *whether*
     the match is niche-shaped, not which type.  Boxed ADTs are unaffected — the
     heap-tag path is already correct for them. *)
  (* A ctor tag on an erased scrutinee may arrive TYPE-qualified ("Tree.Leaf":
     [Lower_match.pat_tag_and_subs] qualifies a nested pattern's bare tag with
     the type the typechecker recorded for it).  The two recovery helpers below
     identify the owning typedef by ctor name, so split the tag into its bare
     ctor and (optional) type qualifier; a qualifier narrows the owners to the
     typedefs whose short name matches it. *)
  let last_seg s =
    match String.rindex_opt s '.' with
    | Some i -> String.sub s (i + 1) (String.length s - i - 1)
    | None -> s
  in
  let split_tag t =
    match String.rindex_opt t '.' with
    | Some i -> (String.sub t (i + 1) (String.length t - i - 1),
                 Some (last_seg (String.sub t 0 i)))
    | None -> (t, None)
  in
  let owner_ok qual tname =
    match qual with
    | None -> true
    | Some q -> String.equal (last_seg tname) q
  in
  let branches_match_niche_shape () =
    let ctor_tags = List.filter_map (fun br ->
      let t = br.Tir.br_tag in
      if String.length t > 0 && t.[0] >= 'A' && t.[0] <= 'Z' then Some (split_tag t) else None
    ) branches in
    ctor_tags <> [] &&
    (* Candidate owners: EVERY variant typedef whose ctor set contains all the
       branch ctor tags — with the scrutinee type erased, any of them could be
       its true type.  Commit to the niche decode only when they ALL classify
       niche-shaped (mirrors [newtype_recovery_payload]'s all-owners ambiguity
       discipline below; any ambiguity keeps Boxed, the status quo).  The
       previous [List.exists] committed on the FIRST niche-shaped owner: a
       single-ctor branch set like ["Row"] matched Csv's niche-shaped
       `CsvRow = CsvEof | Row(List(String))` even when the value was really a
       BOXED `DataFrame.Row = Row(List((String, Value)))` — the niche identity
       decode then bound the box pointer itself as the payload, whose header
       read as an empty list (tag 0 = Nil): DataFrame group_by/inner_join/
       summarize silently returned 0 rows compiled.  Matches that list a
       DISTINGUISHING ctor set (e.g. both CsvEof and Row) are unaffected:
       their only owner is the genuine niche type. *)
    (let owners = List.filter_map (function
       | Tir.TDVariant (tname, variants)
         when (let ctor_names = List.map fst variants in
               List.for_all (fun (t, qual) ->
                   List.mem t ctor_names && owner_ok qual tname) ctor_tags) ->
         Some tname
       | _ -> None) ctx.Llvm_ctx.type_defs in
     owners <> [] &&
     List.for_all (fun tname ->
       Kind.is_niche_shaped ctx.Llvm_ctx.k_table tname) owners)
  in
  (* Newtype analogue of the niche recovery: [lower_match] mints destructured
     sub-pattern variables with [unknown_ty], so a nested match on one (e.g.
     the tuple elements of derived Eq's [match (a, b)], or any hand-written
     nested destructure) reaches here typed [TVar] and would take the boxed
     heap-tag strategy — a load at [scrut+8] — but a Newtype-repr value IS its
     raw payload (tagged scalar or payload heap ptr): SIGSEGV on scalars, a
     garbage tag (non-exhaustive panic) on heap payloads.  A single
     Ctor-tagged branch identifies the type by ctor name: when every variant
     typedef owning that ctor classifies as [Newtype] AND they agree on
     payload tagging, the decode is identical whichever of them the scrutinee
     really is, so we can commit to the Newtype strategy with the typedef's
     payload — matching EAlloc's encode side exactly.  Any ambiguity (a boxed
     type sharing the ctor name, or disagreeing tagging) keeps Boxed, the
     status quo. *)
  let newtype_recovery_payload () : Tir.ty option =
    match branches with
    | [br] when (let t = br.Tir.br_tag in
                 String.length t > 0 && t.[0] >= 'A' && t.[0] <= 'Z') ->
      let (tag, qual) = split_tag br.Tir.br_tag in
      (* Classify the owning type by the SAME name construction/EAlloc uses: the
         BARE type name (its ctor key is "TypeName.CtorName").  A type defined in
         a NON-ENTRY module is registered here under its module-qualified name
         (e.g. "Bytes.Bytes"), but EAlloc and top-level patterns resolve it by the
         bare "Bytes" and so classify it [Boxed] (the runtime constructs `Bytes`
         boxed too — [make_bytes_from_raw]).  If the recovery instead looked up
         the qualified [tname] it would see [Newtype] and take the identity path
         for a boxed value — reading a box header as an empty niche payload
         (compiled `Bytes.concat` returned an empty `Bytes`, hanging forgepm's
         Postgres handshake).  Stripping to the bare name keeps the recovery
         consistent with construction: a genuine (entry-module) newtype is
         registered bare so [last_seg] is a no-op and it still classifies
         [Newtype]. *)
      let owner_reprs = List.filter_map (function
        | Tir.TDVariant (tname, variants)
          when List.exists (fun (c, _) -> c = tag) variants
               && owner_ok qual tname ->
          Some (Kind.repr_of ctx.Llvm_ctx.k_table
                  (Tir.TCon (last_seg tname, [])))
        | _ -> None) ctx.Llvm_ctx.type_defs in
      (match owner_reprs with
       | Kind.Newtype p0 :: rest
         when List.for_all (function
             | Kind.Newtype p ->
               Kind.payload_needs_tag ctx.Llvm_ctx.k_table p
               = Kind.payload_needs_tag ctx.Llvm_ctx.k_table p0
             | _ -> false) rest ->
         Some p0
       | _ -> None)
    | _ -> None
  in
  let effective_repr =
    match Kind.repr_of ctx.Llvm_ctx.k_table scrut_tir_ty_init with
    | Kind.Boxed
      when (match scrut_tir_ty_init with Tir.TVar _ -> true | _ -> false)
           && newtype_recovery_payload () <> None ->
      (match newtype_recovery_payload () with
       | Some p -> Kind.Newtype p
       | None -> Kind.Boxed (* unreachable: guard checked <> None *))
    | Kind.Boxed
      when (
        (* TVar path: scrutinee type unknown (unresolved module body), recover
           niche from the branch constructor names. *)
        ((match scrut_tir_ty_init with Tir.TVar _ -> true | _ -> false)
         && branches_match_niche_shape ())
        ||
        (* Abstract-arg niche path: niche-shaped type name applied to abstract
           (TVar) type arguments -- e.g. TCon("Option", [TVar "_1234"]) produced
           when the scrutinee's typemap entry has an unresolved type variable.
           repr_of_ty conservatively returns Boxed because niche_payload_ok(TVar)
           is false, but the concrete callee decided Niche by its return type.
           The ctor shape is determined by the type name alone, so trust
           is_niche_shaped and emit Niche. *)
        (match scrut_tir_ty_init with
         | Tir.TCon (name, args) when args <> [] ->
           (List.exists (function Tir.TVar _ -> true | _ -> false) args)
           && Kind.is_niche_shaped ctx.Llvm_ctx.k_table name
         | _ -> false)
      ) ->
      Kind.Niche { payload = Tir.TVar "_"; tagged = false }
    | Kind.Boxed
      when (match scrut_tir_ty_init with
            | Tir.TCon (_, []) -> true
            | _ -> false) ->
      (* Concrete niche path: non-generic Option-shaped TCon (e.g. an actor
         message type [Inc(Int) | Probe]) — repr_of_ty returns Boxed because
         the TCon carries no type params, but the variant DEF carries the
         concrete payload type.  Classify from the def so the decode matches
         the EAlloc/EReuse encode exactly:
           - scalar payload  → Niche{tagged=true}: encode stored (v<<1)|1, so
             the match binding must untag.  (Decoding with tagged=false handed
             the raw tagged word to the branch body — an actor handler summed
             tagged payloads: 21 + 11 instead of 10 + 5.)
           - heap payload    → Niche{tagged=false}: value is the payload ptr.
           - niche-UNSAFE payload (e.g. Float) → Boxed, matching the boxed
             encode fallback.
         Non-niche-shaped TCons return None and stay Boxed. *)
      (match scrut_tir_ty_init with
       | Tir.TCon (name, []) ->
         (match Kind.niche_repr_of_concrete ctx.Llvm_ctx.k_table name with
          | Some r -> r
          | None -> Kind.Boxed)
       | _ -> Kind.Boxed)
    | r -> r
  in
  (* Repr audit hook — record the DECODING this match commits to, so mixed
     encode/decode families for a type surface in the MARCH_REPR_AUDIT report.
     Only TCon scrutinees are attributable to a type name; the TVar niche-
     recovery path has no name and is skipped. *)
  (match scrut_tir_ty_init with
   | Tir.TCon (nm, ps) ->
     Llvm_ctx.repr_audit_record ~ty:nm
       ~payload:(match ps with
         | [] -> "?"
         | _ -> String.concat "," (List.map Llvm_eq.mangle_ty_for_eq ps))
       ~family:(match effective_repr with
         | Kind.Newtype _ -> "Newtype"
         | Kind.Niche _   -> "Niche"
         | Kind.Unboxed _ -> "Unboxed"
         | Kind.Boxed     -> "Boxed")
       ~site:("case in " ^ ctx.Llvm_ctx.cur_emit_fn)
   | _ -> ());
  (* Fast path: unboxed aggregate — the value is an LLVM struct in registers.
     One constructor, so there is no tag to read and no branch to select: bind
     each field with [extractvalue] and emit the single arm.  Perceus emits no
     RC ops for these ([Rc_types.needs_rc] is false), so unlike the Newtype and
     Niche paths below there is no scrutinee DecRC to strip. *)
  match effective_repr with
  | Kind.Unboxed { ctor = _; fields } ->
    let sty = match scrut_tir_ty_init with
      | Tir.TCon (name, _) ->
        Kind.unboxed_llvm_name (Kind.canonical_name ctx.Llvm_ctx.k_table name)
      | _ ->
        (* Unreachable: [Repr.repr_of_ty] only answers [Unboxed] for a TCon. *)
        failwith "emit_case: unboxed repr for a non-TCon scrutinee"
    in
    let sv = Llvm_ctx.coerce ctx scrut_ty scrut_val sty in
    let bind_fields (br : Tir.branch) =
      List.iteri (fun i (v : Tir.var) ->
          match List.nth_opt fields i with
          | None ->
            failwith (Printf.sprintf
                        "emit_case: unboxed branch binds field %d of a %d-field \
                         aggregate (arity mismatch — malformed TIR)"
                        i (List.length fields))
          | Some fty_tir ->
            let fty = Llvm_ctx.llvm_ty ctx fty_tir in
            let fv = Llvm_ctx.fresh ctx "ubget" in
            Llvm_ctx.emit ctx
              (Printf.sprintf "%s = extractvalue %s %s, %d" fv sty sv i);
            let slot = Llvm_ctx.alloca_name ctx (Llvm_ctx.llvm_name v.Tir.v_name) in
            Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca %s" slot fty);
            Llvm_ctx.emit ctx
              (Printf.sprintf "store %s %s, ptr %%%s.addr" fty fv slot);
            Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot fty)
        br.Tir.br_vars
    in
    (match branches with
     | [] ->
       (* Wildcard/default-only match *)
       (match default_opt with
        | Some d -> emit_expr ctx d
        | None -> ("ptr", "poison"))
     | [ br ] -> bind_fields br; emit_expr ctx br.Tir.br_body
     | _ ->
       failwith "emit_case: unboxed type has multiple branches (impossible: \
                 the representation is only chosen for single-ctor types)")
  | Kind.Newtype payload ->
    (* Strip a leading DecRC(scrut) from a branch body.
       Perceus inserts DecRC(box) inside the branch assuming box is a heap cell.
       For a newtype, box IS the payload — DecRC would decrement the payload RC,
       leaving our preds binding dangling.  Since box and preds are the same
       object, consuming box's reference and creating preds is a net-zero RC
       change: just drop the DecRC and emit the rest. *)
    let scrut_name = match scrut_atom with Tir.AVar v -> v.Tir.v_name | _ -> "" in
    let strip_decrc body =
      match body with
      | Tir.ESeq (Tir.EDecRC (Tir.AVar v), rest)
      | Tir.ESeq (Tir.EAtomicDecRC (Tir.AVar v), rest)
        when String.equal v.Tir.v_name scrut_name -> rest
      | _ -> body
    in
    (match branches with
     | [] ->
       (* Wildcard/default-only match *)
       (match default_opt with
        | Some d -> emit_expr ctx d
        | None -> ("ptr", "poison"))
     | [br] ->
       (match br.Tir.br_vars with
        | [field_var] ->
          let needs_tag = Kind.payload_needs_tag ctx.Llvm_ctx.k_table payload in
          let (fty, fval) =
            if needs_tag then
              ("i64", Llvm_ctx.emit_untag_known_scalar ctx ~raw:"nt_raw" ~unt:"nt_unt" scrut_val)
            else
              ("ptr", Llvm_ctx.coerce ctx scrut_ty scrut_val "ptr")
          in
          let slot = Llvm_ctx.alloca_name ctx (Llvm_ctx.llvm_name field_var.Tir.v_name) in
          Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca %s" slot fty);
          Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %%%s.addr" fty fval slot);
          Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot fty
        | [] -> ()
        | _ -> failwith "emit_case: newtype branch has multiple field vars (impossible)");
       emit_expr ctx (strip_decrc br.Tir.br_body)
     | _ -> failwith "emit_case: newtype type has multiple branches (impossible)")
  | Kind.Niche { payload = niche_payload; tagged = niche_tagged } ->
    (* Niche fast path: None = 0, Some(x) = x.
       Emit an icmp eq null + conditional br.  Branch bodies handle their own
       RC via Perceus, but for the Some(ptr) case the DecRC Perceus inserts on
       scrut would incorrectly decrement the payload's RC (scrut IS the payload
       in niche encoding) — strip it in that case. *)
    let scrut_name = match scrut_atom with
      | Tir.AVar v -> v.Tir.v_name | _ -> ""
    in
    let strip_decrc_niche body =
      if scrut_name = "" then body
      else
        (* The DecRC for the niche scrutinee may appear anywhere in the leading
           ESeq chain (other owned variables in scope get their own DecRCs
           first).  Walk the full chain and remove the first match. *)
        let rec go e =
          match e with
          | Tir.ESeq (Tir.EDecRC (Tir.AVar v), rest)
          | Tir.ESeq (Tir.EAtomicDecRC (Tir.AVar v), rest)
            when String.equal v.Tir.v_name scrut_name -> rest
          | Tir.ESeq (head, rest) -> Tir.ESeq (head, go rest)
          | _ -> e
        in
        go body
    in
    let snapshot_var_slot_n () = Hashtbl.copy ctx.Llvm_ctx.var_slot in
    let restore_var_slot_n snap =
      Hashtbl.reset ctx.Llvm_ctx.var_slot;
      Hashtbl.iter (Hashtbl.add ctx.Llvm_ctx.var_slot) snap
    in
    (* [slot_ty_n]: `ptr`, or the unboxed struct every arm returns; see
       [predicted_unboxed_join]. *)
    let slot_ty_n =
      match predicted_unboxed_join ctx
              (List.map (fun (br : Tir.branch) -> br.Tir.br_body) branches
               @ Option.to_list default_opt) with
      | Some sty -> sty
      | None -> "ptr"
    in
    let result_slot_n = Llvm_ctx.fresh ctx "res_slot" in
    Llvm_ctx.emit ctx (Printf.sprintf "%s = alloca %s" result_slot_n slot_ty_n);
    (* Same bookkeeping, and the same ownership argument, as [arm_result_tys]
       in the boxed path below — this merge simply never had it.  Measured on
       a 20,000-iteration `Option(Option(Float))` loop (the outer Option is
       niche-encoded because its payload is a heap pointer, the inner one is
       boxed because 0.0 collides with the None niche): 20,000 leaked
       march_float_box cells, one per evaluation, entirely from this merge. *)
    let niche_arm_tys = ref [] in
    let record_niche_arm_ty (body : Tir.expr) (ty : string) =
      if not (arm_diverges body) then niche_arm_tys := ty :: !niche_arm_tys
    in
    let merge_lbl_n = Llvm_ctx.fresh_block ctx "niche_merge" in
    let none_lbl    = Llvm_ctx.fresh_block ctx "niche_none" in
    let some_lbl    = Llvm_ctx.fresh_block ctx "niche_some" in
    let scrut_p = Llvm_ctx.coerce ctx scrut_ty scrut_val "ptr" in
    let is_null = Llvm_ctx.fresh ctx "is_null" in
    Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp eq ptr %s, null" is_null scrut_p);
    Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                     is_null none_lbl some_lbl);
    (* Find the None branch (no br_vars) and Some branch (has br_vars) *)
    let none_branch = List.find_opt (fun br -> br.Tir.br_vars = []) branches in
    let some_branch = List.find_opt (fun br -> br.Tir.br_vars <> []) branches in
    (* None arm *)
    let snap_none = snapshot_var_slot_n () in
    Llvm_ctx.emit_label ctx none_lbl;
    (match none_branch with
     | Some br ->
       let body = strip_decrc_niche br.Tir.br_body in
       let (bty, bval) = emit_expr ctx body in
       record_niche_arm_ty body bty;
       Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %s" slot_ty_n
                   (Llvm_ctx.coerce ctx bty bval slot_ty_n) result_slot_n);
       Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" merge_lbl_n)
     | None ->
       (* Wildcard/default fallback for None *)
       (match default_opt with
        | Some d ->
          let (dty, dval) = emit_expr ctx d in
          record_niche_arm_ty d dty;
          Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %s" slot_ty_n
                      (Llvm_ctx.coerce ctx dty dval slot_ty_n) result_slot_n);
          Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" merge_lbl_n)
        | None -> Llvm_ctx.emit_term ctx "unreachable"));
    restore_var_slot_n snap_none;
    (* Some arm *)
    let snap_some = snapshot_var_slot_n () in
    Llvm_ctx.emit_label ctx some_lbl;
    (match some_branch with
     | Some br ->
       (* An UNBOXED AGGREGATE payload (`Some(P2(1.0, 2.0))` with
          `type P2 = P2(Float, Float)`).  The inline struct cannot sit in the
          niche's single pointer word, so [Llvm_ctx.coerce] boxed it at
          construction and that box IS the `Some` value.  Binding the payload
          as that raw `ptr` left the box with no owner: the scrutinee's
          DecRC is stripped below ("scrut IS the payload"), and the binder's
          type is an aggregate, for which [Rc_types.needs_rc] is false, so
          Perceus drops nothing.  One 32-byte cell leaked per evaluation.
          Bind a COPY of the struct instead, the boxed path's [is_boxed_agg]
          treatment, and release the box below when the scrutinee was
          Perceus-dead here.
          See specs/progress/2026-09-13-niche-aggregate-payload-box-released.md. *)
       (* Decided from the NICHE's payload type, not the branch var's: the
          pattern compiler binds a generic `$f` whose type is the ctor's
          declared `a`, which lowers to `ptr` even when the scrutinee is
          `Option(P2)`. *)
       let niche_agg_ty =
         match br.Tir.br_vars with
         | [_] when not niche_tagged ->
           let lty = Llvm_ctx.llvm_ty ctx niche_payload in
           if Kind.unboxed_of_llvm_ty ctx.Llvm_ctx.k_table lty <> None then Some lty
           else None
         | _ -> None
       in
       (* Bind the field variable to the extracted payload *)
       (match br.Tir.br_vars with
        | [field_var] ->
          let (fty, fval) =
            if niche_tagged then
              ("i64", Llvm_ctx.emit_untag_known_scalar ctx ~raw:"niche_raw" ~unt:"niche_unt" scrut_p)
            else match niche_agg_ty with
              | Some sty -> (sty, Llvm_ctx.coerce ctx "ptr" scrut_p sty)
              | None -> ("ptr", scrut_p)
          in
          let slot = Llvm_ctx.alloca_name ctx (Llvm_ctx.llvm_name field_var.Tir.v_name) in
          Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca %s" slot fty);
          Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %%%s.addr" fty fval slot);
          Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot fty
        | _ -> ());
       (* Strip DecRC(scrut) always: niche has no outer box.
          - None=0: IS_HEAP_PTR(0)=false, was a no-op anyway
          - Some(int): IS_HEAP_PTR(odd)=false, was a no-op anyway
          - Some(ptr): stripping is REQUIRED — scrut IS the payload *)
       let body = strip_decrc_niche br.Tir.br_body in
       (* Releasing the box is right exactly when the scrutinee DIES here.
          Perceus never puts that dec_rc in this arm: a dead scrutinee's
          reference TRANSFERS to the binder (and the binder, an aggregate,
          gets no drop), while a live one has the binder dup'd with an
          `inc_rc` that is inert on a struct slot.  The evidence Perceus does
          leave is in the SIBLING arms: a dead scrutinee is dropped at the head
          of every arm that does not consume it, the None arm or the
          compiler-added default.  Measured on both shapes:
            let v = match o do Some(p) -> ... end          -- `_ -> dec_rc o`
            let a = match o do ... end  (o used again)     -- no dec_rc o
          No evidence means no release, the safe direction (a leak, not a
          free).  Never when the body reuses the scrutinee's cell (FBIP),
          which would write into the box just released. *)
       let rec heads_with_scrut_dec e =
         match e with
         | Tir.ESeq (Tir.EDecRC (Tir.AVar v), _)
         | Tir.ESeq (Tir.EAtomicDecRC (Tir.AVar v), _)
           when String.equal v.Tir.v_name scrut_name -> true
         | Tir.ESeq (_, rest) -> heads_with_scrut_dec rest
         | _ -> false
       in
       let scrut_dies_here =
         scrut_name <> ""
         && ((match none_branch with
              | Some nb -> heads_with_scrut_dec nb.Tir.br_body
              | None -> false)
             || (match default_opt with
                 | Some d -> heads_with_scrut_dec d
                 | None -> false))
       in
       (match niche_agg_ty with
        | Some _ when scrut_dies_here ->
          let rec reuses e =
            match e with
            | Tir.EReuse (Tir.AVar v, _, _) -> String.equal v.Tir.v_name scrut_name
            | Tir.ELet (_, e1, e2) | Tir.ESeq (e1, e2) -> reuses e1 || reuses e2
            | Tir.ECase (_, brs, d) ->
              List.exists (fun b -> reuses b.Tir.br_body) brs
              || Option.fold ~none:false ~some:reuses d
            | Tir.ELetRec (_, b) -> reuses b
            | _ -> false
          in
          if not (reuses body) then
            Llvm_ctx.emit ctx (Printf.sprintf "call void @march_decrc(ptr %s)" scrut_p)
        | _ -> ());
       let (bty, bval) = emit_expr ctx body in
       record_niche_arm_ty body bty;
       Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %s" slot_ty_n
                   (Llvm_ctx.coerce ctx bty bval slot_ty_n) result_slot_n);
       Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" merge_lbl_n)
     | None ->
       (match default_opt with
        | Some d ->
          let (dty, dval) = emit_expr ctx d in
          record_niche_arm_ty d dty;
          Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %s" slot_ty_n
                      (Llvm_ctx.coerce ctx dty dval slot_ty_n) result_slot_n);
          Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" merge_lbl_n)
        | None -> Llvm_ctx.emit_term ctx "unreachable"));
    restore_var_slot_n snap_some;
    Llvm_ctx.emit_label ctx merge_lbl_n;
    let r_n = Llvm_ctx.fresh ctx "niche_r" in
    Llvm_ctx.emit ctx (Printf.sprintf "%s = load %s, ptr %s" r_n slot_ty_n result_slot_n);
    (* A struct-typed slot never held a box: nothing to release.  Otherwise
       release the box this merge's own coerce-to-ptr calls allocated, if any —
       see [finish_ptr_merge].  Identical to the boxed path's merge below; see
       [niche_arm_tys] for the float measurement. *)
    if slot_ty_n <> "ptr" then (slot_ty_n, r_n)
    else finish_ptr_merge ctx ~arm_tys:!niche_arm_tys ~loaded:r_n
  | _ ->

  (* Tags produced by PatLit patterns: lowercase "true"/"false" (Bool),
     integers (Int), ":name" (Atom).  ADT constructor tags are capitalized
     identifiers, so these forms are unambiguous.  A scrutinee matched
     against such tags is an immediate at runtime even when its LLVM value
     is ptr-typed — e.g. an ADT field bound at a TVar type is stored as a
     low-bit-tagged immediate ((n<<1)|1), NOT a heap pointer.  Treating it
     as a heap pointer and loading a ctor tag from it is a wild dereference
     (and LLVM folds the resulting unreachable-defaulted switch into "first
     arm always wins").  See: nested Bool/Int/Atom literal patterns inside
     constructor patterns, e.g. [match r do Ok(true) -> … Ok(false) -> …]. *)
  let is_imm_lit_tag t =
    t = "true" || t = "false"
    || int_of_string_opt t <> None
    || (String.length t > 0 && t.[0] = ':')
    (* A payload-atom arm ([:ok(n)], tag "$Atom.ok"): the scrutinee is an Atom
       value, never a constructor cell, so it takes the immediate path; the
       switch below decodes a payload-atom cell itself. *)
    || Tir_names.atom_payload_tag_name t <> None
  in
  let all_imm_lit_tags =
    branches <> [] &&
    List.for_all (fun br -> is_imm_lit_tag br.Tir.br_tag) branches
  in

  let is_ptr_scrut =
    match scrut_atom with
    | Tir.AVar v ->
      (match v.Tir.v_ty with
       | Tir.TBool | Tir.TInt -> false
       | Tir.TFloat -> false  (* floats are raw `double` scalars, never heap ptrs
                                 at this representation — see the float-chain
                                 branch below (analogous to the string chain),
                                 which fcmp's the coerced-to-double scrutinee
                                 directly rather than loading a ctor tag. *)
       | Tir.TCon ("Atom", []) -> false  (* atoms are i64 scalars *)
       | Tir.TVar _ -> scrut_ty = "ptr"  (* unknown type: trust actual loaded LLVM type.
                                            Pattern-bound vars get TVar "_" from lower.ml;
                                            a Bool/Int field loaded as i64 must not be
                                            treated as a heap pointer. *)
       | _ -> true)
    | Tir.ALit (March_ast.Ast.LitBool _) | Tir.ALit (March_ast.Ast.LitInt _)
    | Tir.ALit (March_ast.Ast.LitAtom _) -> false
    | Tir.ALit (March_ast.Ast.LitFloat _) -> false
    | _ -> scrut_ty = "ptr"
  in
  (* Immediate-literal tags override the repr guess: the value cannot be a
     heap object, so never take the load-ctor-tag path for it. *)
  let is_ptr_scrut = is_ptr_scrut && not all_imm_lit_tags in
  (* The scrutinee is an immediate but its LLVM value is ptr-typed: the raw
     bits are the tagged immediate (n<<1)|1.  Switch labels must be tagged
     the same way (comparing tagged-vs-tagged is exact; untagging via ashr
     would lose bit 63 of 64-bit atom hashes). *)
  let scrut_is_tagged_imm =
    all_imm_lit_tags && scrut_ty = "ptr"
    (* An Atom is a ptr whose bits ARE the atom, in every slot (Kind): its
       switch reads them with a plain ptrtoint and untagged labels. *)
    && not (List.exists (fun br ->
        let t = br.Tir.br_tag in
        (String.length t > 0 && t.[0] = ':')
        || Tir_names.atom_payload_tag_name t <> None) branches) in

  (* Defensive invariant: a branch that binds constructor fields requires the
     heap-pointer path — field loads only happen under [is_ptr_scrut].  An ADT
     ctor branch with binders on a non-ptr scrutinee means type-incorrect TIR
     reached codegen (e.g. an i64 scrutinee matched against Ok(v)/Err(e)); the
     integer switch below would leave [br_vars] unbound, and emit_atom's
     0-arg-global-call fallback turns each use into an undefined symbol that
     only surfaces as a clang link error.  Fail loudly at the source instead. *)
  if not is_ptr_scrut then
    List.iter (fun br ->
        let t = br.Tir.br_tag in
        let is_str_tag = String.length t > 0 && t.[0] = '"' in
        if br.Tir.br_vars <> [] && not (is_imm_lit_tag t) && not is_str_tag then
          failwith (Printf.sprintf
            "LLVM Llvm_ctx.emit: constructor pattern %s(%s) destructures a non-pointer \
             scrutinee%s — type-incorrect TIR reached codegen (the pattern \
             binders can never be bound). This is a compiler bug: the \
             typechecker should have rejected this program."
            t
            (String.concat ", "
               (List.map (fun (v : Tir.var) -> v.Tir.v_name) br.Tir.br_vars))
            (match scrut_atom with
             | Tir.AVar v -> " `" ^ v.Tir.v_name ^ "`"
             | _ -> ""))
      ) branches;

  let merge_lbl   = Llvm_ctx.fresh_block ctx "case_merge" in
  let default_lbl = Llvm_ctx.fresh_block ctx "case_default" in
  let branch_lbls = List.map (fun _ -> Llvm_ctx.fresh_block ctx "case_br") branches in

  (* Alloca slot for the result: `ptr` (Llvm_ctx.coerce scalars via inttoptr),
     or the unboxed aggregate struct every arm provably returns, in which case
     no arm boxes and the merge frees nothing ([predicted_unboxed_join]). *)
  let slot_ty =
    match predicted_unboxed_join ctx
            (List.map (fun (br : Tir.branch) -> br.Tir.br_body) branches
             @ Option.to_list default_opt) with
    | Some sty -> sty
    | None -> "ptr"
  in
  let result_slot = Llvm_ctx.fresh ctx "res_slot" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = alloca %s" result_slot slot_ty);

  (* Track each arm's pre-coercion LLVM type.  When every arm that reaches
     [merge_lbl] is "double", the ptr stored in [result_slot] is a
     freshly-allocated [march_float_box] created solely by THIS emit_case
     call's own coerce-to-ptr calls below (float-boxing Stage 2,
     [Llvm_ctx.coerce]'s ("double","ptr") arm) — never escaped, never aliased,
     never read by anyone else. The merge below can safely unbox-and-free it
     instead of handing the still-live box to the caller as a generic "ptr",
     which is what leaked one [march_alloc_float] cell per case/match
     evaluation (specs/todos/2026-08-11-float-boxing-erasure-boundary-per-call-leak.md).
     Arms that don't reach merge — the `unreachable` default, and any arm
     [arm_diverges] recognises — contribute nothing, so they can't spoil the
     uniform-type proof.  Before [arm_diverges] existed only the first of those
     was excluded, and the non-exhaustive-panic default's "ptr" cost 20,000
     leaked boxes on a 20,000-iteration `Option(Float)` loop
     (specs/progress/2026-08-22-erased-slot-ownership-leaks.md).  The same
     argument covers an unboxed small aggregate's struct type; see
     [finish_ptr_merge], which is what acts on this list. *)
  let arm_result_tys = ref [] in

  (* Record an arm's pre-coercion type unless the arm diverges. *)
  let record_arm_ty (body : Tir.expr) (ty : string) =
    if not (arm_diverges body) then arm_result_tys := ty :: !arm_result_tys
  in

  (* An arm's value, coerced to the slot.  A diverging arm (a [panic] default
     that a tuple match over an unboxed aggregate gets) yields the Unit
     [i64 0], which has no coercion to an [%ub.*] struct: the arm never
     reaches the merge, so its store is dead and [poison] is the honest
     value.  Before this, [store %ub.P2 0] was invalid IR (clang: "integer
     constant must have integer type"). *)
  let coerce_arm (body : Tir.expr) (ty : string) (v : string) =
    if arm_diverges body && ty <> slot_ty
       && (slot_ty = "double"
           || Kind.unboxed_of_llvm_ty ctx.Llvm_ctx.k_table slot_ty <> None)
    then "poison"
    else Llvm_ctx.coerce ctx ty v slot_ty
  in

  (* Detect string-literal case: br_tag starts with '"' *)
  let is_string_case = List.exists (fun br ->
      String.length br.Tir.br_tag > 0 && br.Tir.br_tag.[0] = '"'
    ) branches in

  (* Detect atom case: br_tag starts with ':' — emit switch on i64 FNV1a hashes *)
  let is_payload_atom_case = List.exists (fun br ->
      Tir_names.atom_payload_tag_name br.Tir.br_tag <> None) branches in
  let is_atom_case = is_payload_atom_case || List.exists (fun br ->
      String.length br.Tir.br_tag > 0 && br.Tir.br_tag.[0] = ':'
    ) branches in
  (* The scrutinee as a raw Atom value (odd = nullary, even = payload cell),
     set by the payload-atom switch below; the payload arms read their fields
     from it.  Computed before the switch, so it dominates every arm. *)
  let atom_raw = ref "" in

  (* Detect float-literal case: br_tag starts with '#' (lower.ml's
     pat_tag_and_subs encoding for [Ast.LitFloat], "#<hex-float>" via "%h" —
     see that function's doc comment for why hex rather than decimal).
     Floats cannot participate in an integer `switch` (no total, exact int
     encoding of an arbitrary double — unlike Int/Bool/Atom, which reuse the
     low-bit-tagged immediate representation), so — exactly like the
     string-literal case — this is an if/else fcmp chain, not a switch. *)
  let is_float_case = List.exists (fun br ->
      String.length br.Tir.br_tag > 0 && br.Tir.br_tag.[0] = '#'
    ) branches in

  (* The scrutinee's TIR type — needed both for the switch tag lookup and for
     branch field binding.  Defined early so both uses see it. *)
  let scrut_tir_ty =
    match scrut_atom with Tir.AVar v -> v.Tir.v_ty | _ -> Tir.TUnit
  in

  (* Produce the ctor_info key for a branch tag (keys are "TypeName.CtorName").
     - A BARE tag ("Cons") is qualified with the scrutinee type when known
       ("List.Cons"); otherwise left bare for Llvm_data.ctor_entry's suffix resolver.
     - A QUALIFIED pattern ("Inline.Text", "Md.Inline.Text") carries its own type
       qualifier.  Resolve it to the ctor_info key whose constructor matches AND
       whose type segment matches that qualifier, so a ctor name that collides
       with another type's constructor (e.g. stdlib Xml.XmlNode.Text) is
       disambiguated by the qualifier the user wrote — NOT by Llvm_data.ctor_entry's
       ambiguous last-segment suffix match (which picks by hashtable order and
       was the cause of cross-module first-variant mismatches). *)
  let qualified_br_key br_tag =
    match String.rindex_opt br_tag '.' with
    | None ->
      (match scrut_tir_ty with
       | Tir.TCon (type_name, _) -> type_name ^ "." ^ br_tag
       | _ -> br_tag)
    | Some i ->
      if Hashtbl.mem ctx.Llvm_ctx.ctor_info br_tag then br_tag
      else begin
        let ctor = String.sub br_tag (i + 1) (String.length br_tag - i - 1) in
        let qual = String.sub br_tag 0 i in
        let last_seg s = match String.rindex_opt s '.' with
          | Some j -> String.sub s (j + 1) (String.length s - j - 1) | None -> s in
        let qtail = last_seg qual in
        let matched = Hashtbl.fold (fun k _ acc ->
            match String.rindex_opt k '.' with
            | Some kc
              when String.equal (String.sub k (kc + 1) (String.length k - kc - 1)) ctor
                   && (let ktype = String.sub k 0 kc in
                       String.equal ktype qual || String.equal (last_seg ktype) qtail) ->
              k :: acc
            | _ -> acc
          ) ctx.Llvm_ctx.ctor_info [] in
        (* Sorted, as [Llvm_data.ctor_entry] sorts its candidates: a
           construction keyed "Thing.Shared" and this pattern must land on
           the same one of DcA.Thing.Shared / DcB.Thing.Shared.  Both used to
           take [Hashtbl.fold] order and agreed only because of that. *)
        match List.sort String.compare matched with
        | k :: _ -> k
        | [] -> ctor
      end
  in

  if is_float_case then begin
    (* Float-literal pattern matching: if-else chain of `fcmp oeq double`
       comparisons, analogous to the string chain immediately below (an
       exact-equality if/else cascade rather than a switch).  Unlike the
       string chain, no Llvm_ctx.coerce-to-ptr issue applies here — the scrutinee is
       explicitly coerced to `double` up front (below), so every comparison
       operates on a genuine LLVM `double` value regardless of whether the
       scrutinee arrived as a raw double or (e.g. inside a polymorphic slot)
       a tagged-immediate ptr. *)
    let scrut_dbl = Llvm_ctx.coerce ctx scrut_ty scrut_val "double" in
    let rec emit_chain brs lbls =
      match brs, lbls with
      | [], [] -> Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" default_lbl)
      | br :: rest_brs, lbl :: rest_lbls ->
        let next_lbl = Llvm_ctx.fresh_block ctx "flt_next" in
        (* Decode "#<hex-float>" back to the exact double via the same "%h"
           hex form the encoder used — see pat_tag_and_subs's doc comment. *)
        let hex = String.sub br.Tir.br_tag 1 (String.length br.Tir.br_tag - 1) in
        let f = float_of_string hex in
        let bits = Int64.bits_of_float f in
        let lit = Printf.sprintf "0x%016LX" bits in
        let cmp = Llvm_ctx.fresh ctx "fcmp" in
        Llvm_ctx.emit ctx (Printf.sprintf "%s = fcmp oeq double %s, %s" cmp scrut_dbl lit);
        Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s" cmp lbl next_lbl);
        Llvm_ctx.emit_label ctx next_lbl;
        emit_chain rest_brs rest_lbls
      | _ -> ()
    in
    emit_chain branches branch_lbls
  end else if is_string_case then begin
    (* A switch on the byte length, then a compare with each literal of that
       length, in arm order.  A literal is a pattern, not a TIR value: short
       ones are compared as integer constants, so an arm costs no call and
       needs no string of its own.  Only the native runtime keeps a string's
       bytes in its cell; the WASM one's cell points at them (with the length
       at the same offset), so there every compare is a runtime call. *)
    let lits = List.map2 (fun br lbl ->
        (String.sub br.Tir.br_tag 1 (String.length br.Tir.br_tag - 2), lbl))
        branches branch_lbls in
    let lengths = List.sort_uniq compare (List.map (fun (s, _) -> String.length s) lits) in
    let groups = List.map (fun n -> (n, Llvm_ctx.fresh_block ctx "str_len")) lengths in
    let p = Llvm_ctx.coerce ctx scrut_ty scrut_val "ptr" in
    let field off =
      let r = Llvm_ctx.fresh ctx "sp" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 %d" r p off);
      r in
    let len_p = field 16 in
    let len = Llvm_ctx.fresh ctx "slen" in
    Llvm_ctx.emit ctx (Printf.sprintf "%s = load i64, ptr %s, align 8" len len_p);
    Llvm_ctx.emit_term ctx (Printf.sprintf "switch i64 %s, label %%%s [ %s ]" len default_lbl
        (String.concat " " (List.map (fun (n, l) ->
             Printf.sprintf "i64 %d, label %%%s" n l) groups)));
    (* i1: the string, already known to be as long as [s], is [s]. *)
    let equals s =
      let n = String.length s in
      if n > 32 || not ctx.Llvm_ctx.native_rt then begin
        let (gname, cell) = Llvm_ctx.intern_string_site ctx s in
        let slit = Llvm_ctx.fresh ctx "sl" in
        Llvm_ctx.emit ctx (Printf.sprintf
                    "%s = call ptr @march_string_lit_static(ptr %s, i64 %d, ptr %s)"
                    slit gname n cell);
        let eq = Llvm_ctx.fresh ctx "seq" in
        Llvm_ctx.emit ctx (Printf.sprintf "%s = call i64 @march_string_eq(ptr %s, ptr %s)"
                    eq p slit);
        let cmp = Llvm_ctx.fresh ctx "cmp" in
        Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp ne i64 %s, 0" cmp eq);
        cmp
      end else begin
        (* Every target is little-endian. *)
        let rec go off acc =
          let left = n - off in
          if left = 0 then acc
          else begin
            let (w, bits, const) =
              if left >= 8 then (8, "i64", Int64.to_string (String.get_int64_le s off))
              else if left >= 4 then (4, "i32", Int32.to_string (String.get_int32_le s off))
              else if left >= 2 then (2, "i16", string_of_int (String.get_int16_le s off))
              else (1, "i8", string_of_int (String.get_int8 s off)) in
            let q = field (24 + off) in
            let v = Llvm_ctx.fresh ctx "sw" in
            Llvm_ctx.emit ctx (Printf.sprintf "%s = load %s, ptr %s, align 1" v bits q);
            let c = Llvm_ctx.fresh ctx "cmp" in
            Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp eq %s %s, %s" c bits v const);
            let acc = match acc with
              | None -> c
              | Some a ->
                let b = Llvm_ctx.fresh ctx "cmp" in
                Llvm_ctx.emit ctx (Printf.sprintf "%s = and i1 %s, %s" b a c);
                b in
            go (off + w) (Some acc)
          end in
        Option.value (go 0 None) ~default:"true"
      end in
    List.iter (fun (n, group_lbl) ->
        Llvm_ctx.emit_label ctx group_lbl;
        List.iter (fun (s, lbl) ->
            let next_lbl = Llvm_ctx.fresh_block ctx "str_next" in
            let cmp = equals s in
            Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s" cmp lbl next_lbl);
            Llvm_ctx.emit_label ctx next_lbl)
          (List.filter (fun (s, _) -> String.length s = n) lits);
        Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" default_lbl))
      groups
  end else begin
    (* Detect boolean case: all branch tags are "true"/"false" — emit br i1 *)
    let is_bool_tag t = t = "true" || t = "True" || t = "false" || t = "False" in
    let is_bool_case =
      not is_ptr_scrut &&
      branches <> [] &&
      List.for_all (fun br -> is_bool_tag br.Tir.br_tag) branches
    in
    if is_bool_case then begin
      (* trunc i64 -> i1, then br i1.
         Booleans stored in struct fields come out as ptr (boxed i64); Llvm_ctx.coerce first. *)
      let scrut_i64 = Llvm_ctx.coerce ctx scrut_ty scrut_val "i64" in
      let i1v = Llvm_ctx.fresh ctx "bi" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = trunc i64 %s to i1" i1v scrut_i64);
      let find_lbl tag fallback =
        match List.find_opt (fun br -> is_bool_tag br.Tir.br_tag &&
          (br.Tir.br_tag = tag || br.Tir.br_tag = String.capitalize_ascii tag)) branches with
        | Some br ->
          let idx = fst (List.fold_left (fun (i, found) b ->
              if found then (i, true)
              else if b == br then (i, true) else (i+1, false)
            ) (0, false) branches) in
          List.nth branch_lbls idx
        | None -> fallback
      in
      let true_lbl  = find_lbl "true"  default_lbl in
      let false_lbl = find_lbl "false" default_lbl in
      Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s" i1v true_lbl false_lbl)
    end else begin
      (* Determine switch discriminant (tag or scalar) *)
      let (sw_ty, sw_val) =
        if is_ptr_scrut then ("i32", Llvm_data.emit_load_tag ctx scrut_val)
        else if is_atom_case && not is_payload_atom_case then begin
          (* Nullary atoms only: an Atom is a ptr whose bits are the atom's
             hash (Kind), so switch on them directly.  A payload atom reaching
             this switch is an even cell pointer, which no (odd) label equals:
             it takes the default arm, as it should. *)
          if scrut_ty = "ptr" then begin
            let bits = Llvm_ctx.fresh ctx "atom_bits" in
            Llvm_ctx.emit ctx (Printf.sprintf "%s = ptrtoint ptr %s to i64" bits scrut_val);
            ("i64", bits)
          end else ("i64", Llvm_ctx.coerce ctx scrut_ty scrut_val "i64")
        end
        else if is_payload_atom_case then begin
          (* A payload-atom match ([Tir_names.atom_cell_ctor]).  The scrutinee
             is an Atom, a ptr whose bits are the atom.  Switch on a KEY: the
             atom itself when it is odd (nullary), else the cell's name hash
             with bit 0 cleared, so a payload arm's label (hash - 1, even) can
             never equal a nullary arm's (odd) and [:ok] never matches
             [:ok(n)]. *)
          let raw =
            if scrut_ty = "ptr" then begin
              let bits = Llvm_ctx.fresh ctx "pa_raw" in
              Llvm_ctx.emit ctx (Printf.sprintf "%s = ptrtoint ptr %s to i64" bits scrut_val);
              bits
            end else Llvm_ctx.coerce ctx scrut_ty scrut_val "i64"
          in
          atom_raw := raw;
          let low = Llvm_ctx.fresh ctx "pa_low" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = and i64 %s, 1" low raw);
          let even = Llvm_ctx.fresh ctx "pa_even" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp eq i64 %s, 0" even low);
          let nz = Llvm_ctx.fresh ctx "pa_nz" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp ne i64 %s, 0" nz raw);
          let is_cell = Llvm_ctx.fresh ctx "pa_cell" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = and i1 %s, %s" is_cell even nz);
          let cell_lbl = Llvm_ctx.fresh_block ctx "pa_cellk" in
          let imm_lbl = Llvm_ctx.fresh_block ctx "pa_immk" in
          let key_lbl = Llvm_ctx.fresh_block ctx "pa_key" in
          Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                                    is_cell cell_lbl imm_lbl);
          Llvm_ctx.emit_label ctx cell_lbl;
          let cp = Llvm_ctx.fresh ctx "pa_cp" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = inttoptr i64 %s to ptr" cp raw);
          let h = Llvm_data.emit_load_field ctx cp 0 "i64" in
          let ck = Llvm_ctx.fresh ctx "pa_ckey" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = xor i64 %s, 1" ck h);
          Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" key_lbl);
          Llvm_ctx.emit_label ctx imm_lbl;
          Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" key_lbl);
          Llvm_ctx.emit_label ctx key_lbl;
          let key = Llvm_ctx.fresh ctx "pa_k" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = phi i64 [ %s, %%%s ], [ %s, %%%s ]"
                               key ck cell_lbl raw imm_lbl);
          ("i64", key)
        end
        else if scrut_is_tagged_imm then begin
          (* ptr-typed tagged immediate: switch on the raw bits *)
          let raw = Llvm_ctx.fresh ctx "ti" in
          Llvm_ctx.emit ctx (Printf.sprintf "%s = ptrtoint ptr %s to i64" raw scrut_val);
          ("i64", raw)
        end
        else ("i64", scrut_val)
      in

      (* Build switch arms, deduplicating by tag to prevent LLVM IR validation
         errors. Duplicate tags can occur in dead code blocks generated by the
         TCO pass when the scrutinee variable has the wrong TIR type (e.g. typed
         as Auth but matched with Option-like Some/None patterns). *)
      let seen_tags = Hashtbl.create 4 in
      let cases_str = List.filter_map (fun (br, lbl) ->
          let tag_str =
            if is_ptr_scrut then
              let e = Llvm_data.ctor_entry ctx (qualified_br_key br.Tir.br_tag) (List.length br.Tir.br_vars) in
              string_of_int e.Llvm_ctx.ce_tag
            else begin
              let v =
                if is_atom_case then begin
                  (* Atom tags are ":NAME" — must match emit_atom's interning —
                     or "$Atom.NAME" for a payload arm, whose key is the hash
                     with bit 0 cleared (see the discriminant above). *)
                  let payload_name = Tir_names.atom_payload_tag_name br.Tir.br_tag in
                  let name = match payload_name with
                    | Some n -> n
                    | None -> String.sub br.Tir.br_tag 1 (String.length br.Tir.br_tag - 1) in
                  let h = Llvm_ctx.atom_hash name in
                  (* Also register match-arm atoms in the show reverse table:
                     an atom named only as a pattern tag (e.g. a `:get` from
                     Http.method matched but never written as a value literal)
                     must still render as `:get` if later shown. *)
                  Hashtbl.replace ctx.Llvm_ctx.atom_names h name;
                  if payload_name <> None then Int64.logxor h 1L
                  else Llvm_ctx.atom_word ~wasm32:ctx.Llvm_ctx.wasm32 h
                end else
                  match Int64.of_string_opt br.Tir.br_tag with
                  | Some n -> n
                  | None -> 0L
              in
              (* Tagged-immediate scrutinee: tag the label the same way the
                 store tagged the value — (v << 1) | 1. *)
              let v =
                if scrut_is_tagged_imm && not is_atom_case
                then Int64.logor (Int64.shift_left v 1) 1L
                else v
              in
              Int64.to_string v
            end
          in
          if Hashtbl.mem seen_tags tag_str then None
          else begin
            Hashtbl.add seen_tags tag_str ();
            Some (Printf.sprintf "%s %s, label %%%s" sw_ty tag_str lbl)
          end
        ) (List.combine branches branch_lbls) in
      let cases_part = String.concat "\n      " cases_str in
      Llvm_ctx.emit_term ctx (Printf.sprintf "switch %s %s, label %%%s [\n      %s\n  ]"
                       sw_ty sw_val default_lbl cases_part)
    end
  end;

  (* [strip_scrut_decrc] and [body_reuses_scrut] live in [Case_handoff],
     shared with the RC-balance verifier; see their docs there. *)
  let strip_scrut_decrc = Case_handoff.strip_scrut_decrc in
  let body_reuses_scrut = Case_handoff.body_reuses_scrut in

  (* Per-branch var_slot snapshot.

     Each ECase branch introduces its own bindings via [Llvm_ctx.alloca_name], which
     mutates [ctx.Llvm_ctx.var_slot].  Without restoring [var_slot] between branches,
     a shadow binding introduced by an earlier branch (e.g. [Between(e,lo,hi)]
     shadowing the function's [e] parameter) leaves [var_slot["e"]] pointing
     at the shadow slot (%e_1.addr) for all subsequent branches — so a short
     branch that references the OUTER [e] (typically the scrutinee-free
     DecRC synthesised by Perceus) loads from the wrong, uninitialised slot
     and crashes inside march_decrc_local.

     Only [var_slot] is snapshotted.  [local_names] must remain monotonic
     (it is the uniquifier for LLVM SSA names across the whole function —
     the same shadow name in two sibling branches must get distinct suffixes
     %e_1.addr / %e_2.addr, else LLVM rejects the duplicate definition).
     [var_llvm_ty] is keyed by the uniquified slot name so has no aliasing
     problem and also stays monotonic. *)
  let snapshot_var_slot () = Hashtbl.copy ctx.Llvm_ctx.var_slot in
  let restore_var_slot snap =
    Hashtbl.reset ctx.Llvm_ctx.var_slot;
    Hashtbl.iter (Hashtbl.add ctx.Llvm_ctx.var_slot) snap
  in

  (* Emit branch blocks *)
  List.iter2 (fun br lbl ->
    let snap = snapshot_var_slot () in
    Llvm_ctx.emit_label ctx lbl;
    (* Bind branch variables from scrutinee fields *)
    let heap_field_vals = ref [] in
    (* Fields that are physically a march_float_box in an ERASED slot — see the
       [is_boxed_float] comment at the binding site below. *)
    let boxed_float_field_vals = ref [] in
    (* The same boxes when the body REUSES the cell: released by the reuse
       emitter instead (see [Llvm_ctx.reuse_orphan_boxes]). *)
    let reuse_orphan_vals = ref [] in
    (* FBIP whole-cell reuse changes who releases an erased Float field's box,
       so it has to be known BEFORE the fields are bound.  The binder is a
       copy either way; when the body reuses the scrutinee's own storage the
       box is not released here but by the reuse emitter, on the path where
       the cell is taken over in place or freed (a reconstruction re-boxes
       into the reused cell, so the old box in the slot has no owner left).
       See [reuse_orphan_vals]. *)
    let body_reuses_scrut_here =
      match scrut_atom with
      | Tir.AVar v -> body_reuses_scrut v.Tir.v_name br.Tir.br_body
      | _ -> false
    in
    (* The same question for the erased-box release below, asked of every
       [let] copy of the scrutinee too: after inlining the case is often on
       [o] while the reuse token is the [$t] that [o] copies. *)
    let orphan_key = match scrut_atom with
      | Tir.AVar v -> Some (Llvm_ctx.alias_root ctx v.Tir.v_name) | _ -> None in
    let body_reuses_scrut_or_alias = match orphan_key with
      | None -> false
      | Some root ->
        body_reuses_scrut_here
        || body_reuses_scrut root br.Tir.br_body
        || Hashtbl.fold (fun k r acc ->
             acc || (String.equal r root && body_reuses_scrut k br.Tir.br_body))
             ctx.Llvm_ctx.let_alias false
    in
    if is_ptr_scrut then begin
      let entry = Llvm_data.ctor_entry ctx (qualified_br_key br.Tir.br_tag) (List.length br.Tir.br_vars) in
      (* Concrete field types — uses scrutinee type to instantiate type variables.
         For polymorphic ctors like Cons('a, List('a)) with scrutinee List(Int),
         this gives [TInt, TCon("List",[TInt])] instead of [TVar "a", ...]. *)
      let concrete_fields =
        Llvm_data.resolve_ctor_fields ctx scrut_tir_ty br.Tir.br_tag (List.length br.Tir.br_vars)
      in
      (* Tuple AND variant fields both follow the UNIFORM slot convention
         (ee23036): scalars are low-bit tagged at construction (Llvm_ctx.coerce i64→ptr)
         and read back as ptr, then untagged conditionally by `Llvm_ctx.coerce ptr→i64`
         (which ashr's only odd/tagged values).  So load EVERY field via
         ce_fields — "ptr" for the synthetic $TupleN entry and for a ctor's
         generic TVar fields — never the concrete native type.  Loading a tuple
         scalar as raw i64 (49ecfbe, which predated the tagging build) read the
         tagged value verbatim — Int 0 → 1, 5 → 11, Bool true → 3 — the moment a
         tuple flowed through a pattern match.  concrete_fields is still used
         below to decide which fields are genuine heap pointers (for IncRC). *)
      List.iteri (fun i (v : Tir.var) ->
        let field_ty = match List.nth_opt entry.Llvm_ctx.ce_fields i with
          | Some t -> Llvm_ctx.llvm_field_ty ctx t | None -> Llvm_ctx.llvm_ty ctx v.Tir.v_ty in
        let fv = Llvm_data.emit_load_field ctx scrut_val i field_ty in
        (* Concrete field type, with the scrutinee's type arguments resolved.
           Use it (not [field_ty]) to decide which fields are genuine heap
           pointers, so scalar fields (Int, Bool, Float) in polymorphic ctors
           are NOT IncRC'd.  Also guard on field_ty: when the scrutinee's TIR
           type is TVar "_" (unknown — happens for sub-vars from the
           pattern-matrix compiler), Llvm_data.resolve_ctor_fields falls back
           to a TVar "_" placeholder, making concrete_field_ty = "ptr" even for
           primitive fields.  field_ty is always correct (resolved via the
           concrete ctor_info key) so using both as a conjunction prevents
           false positives. *)
        let concrete_field_ty = match List.nth_opt concrete_fields i with
          | Some t -> Llvm_ctx.llvm_ty ctx t | None -> field_ty in
        (* A FLOAT IN AN ERASED SLOT.  The ctor's declared field is generic
           (ce_fields says "ptr") but the scrutinee instantiates it at Float,
           so what the slot physically holds is a march_alloc_float BOX, not
           the double — [Option(Float)] is the everyday instance, and it is
           niche-UNSAFE (0.0 bitcasts to the None niche) so it cannot escape
           into the unboxed representation.

           Bind the raw double, exactly as Llvm_toplevel.emit_fn's
           [is_apply_wrapper && ty = "double"] prologue does for a Float
           parameter arriving through the same uniform-ptr ABI.  Binding the
           BOX instead is what leaked: the box's reference belongs to the
           cell, the destructure transfers it to this binder (the cell's free
           is shallow), and the binder is a Float — [Rc_types.needs_rc TFloat]
           is false, so Perceus emits no drop for it and the transferred
           reference died on the floor.  Copying the double out means the
           binder aliases nothing, which is what makes the release below a
           release of a genuinely unowned box rather than of a live one. *)
        let is_boxed_float =
          concrete_field_ty = "double" && field_ty = "ptr"
        in
        (* AN UNBOXED AGGREGATE IN AN ERASED SLOT — the Milestone-3 analogue of
           the Float case just above, and it needs the same treatment for the
           same reason.  The slot physically holds the BOX [Llvm_ctx.coerce]
           built at construction (a heap slot is 8 bytes, so an inline
           aggregate can never be stored inline in one — see
           [Llvm_ctx.llvm_field_ty]).  Bind a COPY of the struct rather than
           the box: the box's reference belongs to the cell, and the binder's
           type is an aggregate for which [Rc_types.needs_rc] is false, so
           Perceus would emit no drop and a transferred reference would die on
           the floor.  Copying means the binder aliases nothing, which is what
           lets the release below be a release of a genuinely unowned box. *)
        let is_boxed_agg =
          (not is_boxed_float) && field_ty = "ptr"
          && Kind.unboxed_of_llvm_ty ctx.Llvm_ctx.k_table concrete_field_ty <> None
        in
        let bind_ty =
          if is_boxed_float then "double"
          else if is_boxed_agg then concrete_field_ty
          else field_ty in
        let bind_val =
          if is_boxed_float then begin
            let d = Llvm_ctx.fresh ctx "fbxf" in
            Llvm_ctx.emit ctx
              (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" d fv);
            d
          end else if is_boxed_agg then Llvm_ctx.coerce ctx "ptr" fv concrete_field_ty
          else fv
        in
        let slot = Llvm_ctx.alloca_name ctx (Llvm_ctx.llvm_name v.Tir.v_name) in
        Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca %s" slot bind_ty);
        Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %%%s.addr" bind_ty bind_val slot);
        Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot bind_ty;
        if concrete_field_ty = "ptr" && field_ty = "ptr" then
          heap_field_vals := fv :: !heap_field_vals
        else if (is_boxed_float || is_boxed_agg) && body_reuses_scrut_or_alias then
          reuse_orphan_vals := fv :: !reuse_orphan_vals
        else if is_boxed_float || is_boxed_agg then
          (* Both bind a copy, so both leave an unowned box behind — the list
             is "boxes the cell owns and the binder does not". *)
          boxed_float_field_vals := fv :: !boxed_float_field_vals
      ) br.Tir.br_vars
    end else if Tir_names.atom_payload_tag_name br.Tir.br_tag <> None then begin
      (* A payload-atom arm: the switch only reaches it for a cell, so
         [atom_raw] is a cell pointer.  Payload slot i holds the value in
         uniform form; bind it as the binder's type would read it from any
         erased slot (a Float is copied out of its box, an unboxed aggregate
         out of its box, everything else stays the uniform ptr its uses
         untag).

         Ownership.  When the arm CONSUMES the scrutinee, Perceus starts its
         body with the scrutinee's release and treats the binders as owned.
         An atom cell's destructor (MARCH_ATOM_TAG, march_runtime.c) releases
         the payload itself whenever the cell is freed, so the hand-over is:
         every binder takes its own reference here, before the body's release
         runs; if that release frees the cell, the destructor drops the cell's
         references and the binders' are the ones left.  Correct whether the
         cell was unique or shared, with no rc test.  When the scrutinee is
         BORROWED (live after the match) the binders are borrowed too and take
         nothing.  Perceus never reuses an atom cell in place (see
         [Perceus_core]'s scrutinee free), so there is no EReuse case. *)
      let owns_fields = match scrut_atom with
        | Tir.AVar sv -> strip_scrut_decrc sv.Tir.v_name br.Tir.br_body <> None
        | _ -> false
      in
      let cp = Llvm_ctx.fresh ctx "pa_arm" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = inttoptr i64 %s to ptr" cp !atom_raw);
      List.iteri (fun i (v : Tir.var) ->
          let fv = Llvm_data.emit_load_field ctx cp
              (Tir_names.atom_cell_payload_slot i) "ptr" in
          let want = Llvm_ctx.llvm_ty ctx v.Tir.v_ty in
          let (bind_ty, bind_val) =
            if want = "double" then begin
              let d = Llvm_ctx.fresh ctx "pa_f" in
              Llvm_ctx.emit ctx
                (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" d fv);
              ("double", d)
            end else if Kind.unboxed_of_llvm_ty ctx.Llvm_ctx.k_table want <> None then
              (want, Llvm_ctx.coerce ctx "ptr" fv want)
            else begin
              if owns_fields then
                Llvm_ctx.emit ctx (Printf.sprintf "call void @march_incrc(ptr %s)" fv);
              ("ptr", fv)
            end
          in
          let slot = Llvm_ctx.alloca_name ctx (Llvm_ctx.llvm_name v.Tir.v_name) in
          Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca %s" slot bind_ty);
          Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %%%s.addr" bind_ty bind_val slot);
          Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot bind_ty)
        br.Tir.br_vars
    end;
    (* Hand the reuse emitters the boxes this branch's binders copied out of a
       cell its body takes over (FBIP).  Binding a copy and releasing the box
       when the cell is reused in place, or freed, is the reuse-path twin of
       the march_decrc_freed release below.  Binding the BOX instead, as this
       path did until 2026-10-12, leaked it whenever the body used the value
       as a Float: [Some(f) -> Ok(f)] re-boxed [f] into the reused cell and
       [Some(f) -> N(f)] stored the raw double, orphaning the old box either
       way — one box per Json number parsed. *)
    let reuse_key =
      if !reuse_orphan_vals <> [] then orphan_key else None in
    let prev_orphans = match reuse_key with
      | Some k ->
        let prev = Hashtbl.find_opt ctx.Llvm_ctx.reuse_orphan_boxes k in
        Hashtbl.replace ctx.Llvm_ctx.reuse_orphan_boxes k (List.rev !reuse_orphan_vals);
        prev
      | None -> None in
    (* When this branch has heap fields AND the body starts with dec_rc(scrutinee),
       use march_decrc_freed to conditionally IncRC extracted child pointers.
       This is necessary for correctness when the scrutinee is shared (RC > 1):
       dec_rc doesn't free the parent, so children are still owned by parent
       AND by the extracted variables — we need IncRC to resolve the double-ownership. *)
    let scrut_name = match scrut_atom with
      | Tir.AVar v -> Some v.Tir.v_name | _ -> None
    in
    let settles_token sn body =
      Case_handoff.reuse_is_last_mention sn body
      (* An actor's state is always written in place. *)
      && not (match scrut_atom with
          | Tir.AVar { Tir.v_ty = Tir.TCon (n, _); _ } ->
            Kind.is_actor_struct_type ctx.Llvm_ctx.k_table n
          | _ -> false)
      (* Nor may the body read the cell under another name. *)
      && not (Hashtbl.fold (fun k _ acc ->
          acc || (not (String.equal k sn)
                  && String.equal (Llvm_ctx.alias_root ctx k) (Llvm_ctx.alias_root ctx sn)
                  && Perceus_liveness.name_free_in k body))
          ctx.Llvm_ctx.let_alias false)
      && (let root = Llvm_ctx.alias_root ctx sn in
          String.equal root sn || not (Perceus_liveness.name_free_in root body))
    in
    let settled = ref None in
    let body_to_emit =
      match scrut_name, !heap_field_vals with
      | Some sn, (_ :: _ as fields) ->
        let fboxes = !boxed_float_field_vals in
        (match strip_scrut_decrc sn br.Tir.br_body with
         | Some (_scrut_v, rest) ->
           (* Take the fields out of the cell and release it.  The ORDER on the
              shared path is the point (march-language/march#1266): the fields
              are IncRC'd BEFORE the cell is released, never after.  Releasing
              first and incrementing afterwards is only sound on one thread.
              When another thread holds the other reference (a list captured
              by a task_spawn closure and still walked by the spawner), it can
              release the cell between our decrement and our increments, see
              the count reach 0, take the fields over without an increment and
              free them; our increments then land on freed memory.

              So: load the count first.  rc == 1 means this frame holds the
              only reference and nobody can race it (no other holder exists to
              increment or release it; a stale read can only show a count
              above 1, which takes the always-correct shared path, so a
              monotonic load is enough: march_decrc_freed's acq_rel RMW does
              the synchronising before the free).  Then release the cell
              (march_decrc_freed frees the shell) and the fields' references
              pass to the binders, as before.  Otherwise IncRC each field while
              the cell still keeps them alive, then release the cell; if that
              release turns out to free it after all (the other holder let go
              in between), the cell's references to the fields came to us as
              well, so give the extra ones back. *)
           let rc = Llvm_ctx.fresh ctx "scrut_rc" in
           Llvm_ctx.emit ctx (Printf.sprintf
             "%s = load atomic i64, ptr %s monotonic, align 8" rc scrut_val);
           let uniq = Llvm_ctx.fresh ctx "scrut_uniq" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp eq i64 %s, 1" uniq rc);
           let unique_lbl = Llvm_ctx.fresh_block ctx "br_unique" in
           let shared_lbl = Llvm_ctx.fresh_block ctx "br_shared" in
           let late_lbl   = Llvm_ctx.fresh_block ctx "br_shared_freed" in
           let body_lbl   = Llvm_ctx.fresh_block ctx "br_body" in
           Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                            uniq unique_lbl shared_lbl);
           (* Shared path: IncRC each extracted heap field, then release the
              cell.  Erased-slot Float boxes are absent from the increments:
              the binder holds a COPY of the double (see [is_boxed_float]
              above), so it aliases nothing to account for; the cell keeps
              owning the box unless the release below frees it. *)
           Llvm_ctx.emit_label ctx shared_lbl;
           List.iter (fun fv ->
             Llvm_ctx.emit ctx (Printf.sprintf "call void @march_incrc(ptr %s)" fv)
           ) fields;
           let freed = Llvm_ctx.fresh ctx "freed" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = call i64 @march_decrc_freed(ptr %s)"
                       freed scrut_val);
           let freed_bool = Llvm_ctx.fresh ctx "freed_b" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp ne i64 %s, 0" freed_bool freed);
           Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                            freed_bool late_lbl body_lbl);
           (* The release freed the cell after all: its references to the
              fields are ours now on top of the increments above (drop one of
              each; we still hold the other, so none of these frees), and its
              Float boxes have no owner left, as on the unique path. *)
           Llvm_ctx.emit_label ctx late_lbl;
           List.iter (fun fv ->
             Llvm_ctx.emit ctx (Printf.sprintf "call void @march_decrc(ptr %s)" fv)
           ) (fields @ fboxes);
           Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" body_lbl);
           (* Unique path: the cell has just been freed, so each ordinary heap
              field's reference transfers to its binder and Perceus will drop
              it later — nothing to do for those.  An erased-slot Float box has
              no such successor: its binder is a raw double, [needs_rc TFloat]
              is false, and the cell's free is shallow — so its reference has
              no owner at all from here on and this is the one place that can
              release it.  It is emitted on the FREED path only, which is
              exactly the proof that nobody else still holds the box. *)
           Llvm_ctx.emit_label ctx unique_lbl;
           let ufreed = Llvm_ctx.fresh ctx "freed" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = call i64 @march_decrc_freed(ptr %s)"
                       ufreed scrut_val);
           List.iter (fun fv ->
             Llvm_ctx.emit ctx (Printf.sprintf "call void @march_decrc(ptr %s)" fv)
           ) fboxes;
           Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" body_lbl);
           Llvm_ctx.emit_label ctx body_lbl;
           rest   (* emit the rest of the body without the leading dec_rc *)
         | None when settles_token sn br.Tir.br_body ->
           (* The reuse is the scrutinee's last mention, so settle here who
              gets the cell.  The releases that lead the arm go first: one of
              them may be the parent that holds the other reference.  Then
              unique: the cell is the token, its fields pass to the binders.
              Shared: as on the leading-dec path above, IncRC the fields,
              release the cell, and hand on a null token.  See
              [Case_handoff.reuse_is_last_mention]. *)
           let first, rest =
             Case_handoff.leading_releases ~binders:br.Tir.br_vars br.Tir.br_body in
           let tail = ctx.Llvm_ctx.tco_in_tail and ret = ctx.Llvm_ctx.norm_ret_pos in
           ctx.Llvm_ctx.tco_in_tail <- false;
           ctx.Llvm_ctx.norm_ret_pos <- false;
           List.iter (fun op -> ignore (emit_expr ctx op)) first;
           ctx.Llvm_ctx.tco_in_tail <- tail;
           ctx.Llvm_ctx.norm_ret_pos <- ret;
           let rc = Llvm_ctx.fresh ctx "scrut_rc" in
           Llvm_ctx.emit ctx (Printf.sprintf
             "%s = load atomic i64, ptr %s acquire, align 8" rc scrut_val);
           let uniq = Llvm_ctx.fresh ctx "scrut_uniq" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp eq i64 %s, 1" uniq rc);
           let slot = Llvm_ctx.alloca_name ctx (Llvm_ctx.llvm_name sn) in
           Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot "ptr";
           Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca ptr" slot);
           Llvm_ctx.emit ctx (Printf.sprintf "store ptr %s, ptr %%%s.addr" scrut_val slot);
           let shared_lbl = Llvm_ctx.fresh_block ctx "tok_shared" in
           let late_lbl   = Llvm_ctx.fresh_block ctx "tok_shared_freed" in
           let body_lbl   = Llvm_ctx.fresh_block ctx "tok_body" in
           Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                            uniq body_lbl shared_lbl);
           Llvm_ctx.emit_label ctx shared_lbl;
           Llvm_ctx.emit ctx (Printf.sprintf "store ptr null, ptr %%%s.addr" slot);
           List.iter (fun fv ->
             Llvm_ctx.emit ctx (Printf.sprintf "call void @march_incrc(ptr %s)" fv)
           ) fields;
           let freed = Llvm_ctx.fresh ctx "freed" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = call i64 @march_decrc_freed(ptr %s)"
                       freed scrut_val);
           let freed_bool = Llvm_ctx.fresh ctx "freed_b" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp ne i64 %s, 0" freed_bool freed);
           Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                            freed_bool late_lbl body_lbl);
           (* Another thread let go in between and this release freed the
              cell: give back its references to the fields and its boxes.
              Out of line: inlined, the pointer tests shared with the
              increments above cost the whole function two saved registers
              (10% on bench/tree_transform.march). *)
           Llvm_ctx.emit_label ctx late_lbl;
           List.iter (fun fv ->
             Llvm_ctx.emit ctx
               (Printf.sprintf "call void @march_decrc(ptr %s) cold noinline" fv)
           ) (fields @ !reuse_orphan_vals);
           Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" body_lbl);
           Llvm_ctx.emit_label ctx body_lbl;
           settled := Some sn;
           rest
         | None when body_reuses_scrut sn br.Tir.br_body ->
           (* Reuse counterpart of the leading-dec shared path.  The scrutinee
              box is NOT freed at entry — the tail EReuse consumes it.  So here
              we only READ the RC (non-consuming) and, when shared (RC > 1),
              IncRC the extracted heap fields before the body moves them into a
              consuming callee.  No dec/free at entry: the EReuse performs the
              single box-level dec on its rc>1 path. *)
           let rc = Llvm_ctx.fresh ctx "scrut_rc" in
           Llvm_ctx.emit ctx (Printf.sprintf
             "%s = load atomic i64, ptr %s acquire, align 8" rc scrut_val);
           let shared = Llvm_ctx.fresh ctx "scrut_shared" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp sgt i64 %s, 1" shared rc);
           let unique_lbl = Llvm_ctx.fresh_block ctx "rb_unique" in
           let shared_lbl = Llvm_ctx.fresh_block ctx "rb_shared" in
           let body_lbl   = Llvm_ctx.fresh_block ctx "rb_body" in
           Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                            shared shared_lbl unique_lbl);
           (* Shared path: dup each extracted heap field. *)
           Llvm_ctx.emit_label ctx shared_lbl;
           List.iter (fun fv ->
             Llvm_ctx.emit ctx (Printf.sprintf "call void @march_incrc(ptr %s)" fv)
           ) fields;
           Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" body_lbl);
           (* Unique path: nothing to do. *)
           Llvm_ctx.emit_label ctx unique_lbl;
           Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" body_lbl);
           Llvm_ctx.emit_label ctx body_lbl;
           br.Tir.br_body
         | None -> br.Tir.br_body)
      | Some sn, [] when !boxed_float_field_vals <> [] ->
        (* No ordinary heap fields, but at least one erased-slot Float box.
           Same shape as the arm above, minus the shared-path IncRC (a Float
           binder is a copied double and aliases nothing): split on
           march_decrc_freed purely so the box release lands on the path where
           the cell is provably gone.  The EReuse guard from the [] arm below
           is kept — when the body reuses the scrutinee's storage the leading
           dec must be stripped without a substitute release, or the reused
           cell is torn down under the EReuse. *)
        let fboxes = !boxed_float_field_vals in
        (match strip_scrut_decrc sn br.Tir.br_body with
         | Some (_, rest) when body_reuses_scrut sn rest -> rest
         | Some (_, rest) ->
           let freed = Llvm_ctx.fresh ctx "freed" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = call i64 @march_decrc_freed(ptr %s)"
                       freed scrut_val);
           let freed_bool = Llvm_ctx.fresh ctx "freed_b" in
           Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp ne i64 %s, 0" freed_bool freed);
           let unique_lbl = Llvm_ctx.fresh_block ctx "fb_unique" in
           let body_lbl   = Llvm_ctx.fresh_block ctx "fb_body" in
           Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                            freed_bool unique_lbl body_lbl);
           Llvm_ctx.emit_label ctx unique_lbl;
           List.iter (fun fv ->
             Llvm_ctx.emit ctx (Printf.sprintf "call void @march_decrc(ptr %s)" fv)
           ) fboxes;
           Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" body_lbl);
           Llvm_ctx.emit_label ctx body_lbl;
           rest
         | None -> br.Tir.br_body)
      | Some sn, [] ->
        (* No heap fields; still need to strip a leading dec_rc(scrut) if the body
           also contains an EReuse(scrut) — otherwise dec_rc and EReuse both
           release the scrutinee, causing RC underflow on the EReuse Llvm_ctx.fresh path. *)
        (match strip_scrut_decrc sn br.Tir.br_body with
         | Some (_, rest) when body_reuses_scrut sn rest -> rest
         | _ -> br.Tir.br_body)
      | _ -> br.Tir.br_body
    in
    (* Off for an arm that did not settle: the name may shadow one that did. *)
    let outer_settled = match scrut_name with
      | Some sn -> Hashtbl.mem ctx.Llvm_ctx.settled_tokens sn | None -> false in
    let mark on = match scrut_name with
      | Some sn when on -> Hashtbl.replace ctx.Llvm_ctx.settled_tokens sn ()
      | Some sn -> Hashtbl.remove ctx.Llvm_ctx.settled_tokens sn
      | None -> () in
    mark (!settled <> None);
    let (br_ty, br_val) = emit_expr ctx body_to_emit in
    mark outer_settled;
    (match reuse_key, prev_orphans with
     | Some k, Some prev -> Hashtbl.replace ctx.Llvm_ctx.reuse_orphan_boxes k prev
     | Some k, None -> Hashtbl.remove ctx.Llvm_ctx.reuse_orphan_boxes k
     | None, _ -> ());
    record_arm_ty body_to_emit br_ty;
    let stored = coerce_arm body_to_emit br_ty br_val in
    Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %s" slot_ty stored result_slot);
    Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" merge_lbl);
    restore_var_slot snap
  ) branches branch_lbls;

  (* Default arm *)
  let snap_default = snapshot_var_slot () in
  Llvm_ctx.emit_label ctx default_lbl;
  (match default_opt with
   | None ->
     (* Is the scrutinee's runtime SHAPE statically unproven?  After
        monomorphization a concrete type has been specialized away, so a type
        variable left in the scrutinee type (bare, or as a tuple/record element)
        means the value is GENUINELY erased at runtime — the fingerprint of a
        reflection builtin like [record_entries], whose element values are typed
        as an unconstrained [a] and may not actually be the tuple/record/ctor the
        pattern assumes.  In that case emitting `unreachable` for the switch
        default lets LLVM prove the default dead and fold the tag check away, so
        a wrong-shaped value (a String reaching a tuple pattern) silently falls
        into the field-load arm → destructured as garbage → SIGSEGV downstream.
        Panic cleanly like the interpreter's "Non-exhaustive pattern match"
        instead; the side-effecting call also keeps the tag check live so the
        mismatch is actually caught.  Concrete scrutinees keep `unreachable`
        (LLVM folds the single-arm switch — no runtime cost). *)
     let rec shape_unproven = function
       | Tir.TVar _        -> true
       | Tir.TTuple ts     -> List.exists shape_unproven ts
       | Tir.TRecord fs    -> List.exists (fun (_, t) -> shape_unproven t) fs
       | _                 -> false
     in
     if shape_unproven scrut_tir_ty_init then begin
       (* Include the enclosing function so a suite-wide failure report can be
          clustered by root cause without a debugger (77 identical anonymous
          messages in the first depot inventory run were unattributable). *)
       let msg = Printf.sprintf
         "match failure: value did not match any pattern arm (in %s)"
         (if ctx.Llvm_ctx.cur_emit_fn = "" then "?" else ctx.Llvm_ctx.cur_emit_fn) in
       let gname = Llvm_ctx.intern_string ctx msg in
       let slit = Llvm_ctx.fresh ctx "mfail" in
       Llvm_ctx.emit ctx (Printf.sprintf
         "%s = call ptr @march_string_lit(ptr %s, i64 %d)"
         slit gname (String.length msg));
       Llvm_ctx.emit ctx (Printf.sprintf "call void @march_panic(ptr %s)" slit);
       Llvm_ctx.emit_term ctx "unreachable"
     end else
       Llvm_ctx.emit_term ctx "unreachable"
   | Some d ->
     let (d_ty, d_val) = emit_expr ctx d in
     record_arm_ty d d_ty;
     let stored = coerce_arm d d_ty d_val in
     Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %s" slot_ty stored result_slot);
     Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" merge_lbl));
  restore_var_slot snap_default;

  Llvm_ctx.emit_label ctx merge_lbl;
  let r = Llvm_ctx.fresh ctx "case_r" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = load %s, ptr %s" r slot_ty result_slot);
  (* A struct-typed slot never held a box.  Otherwise: uniform arm type → the
     box is ours alone (see [arm_result_tys]'s doc comment above); unbox and
     free it here instead of leaking it into the caller as an opaque live ptr.
     See [finish_ptr_merge]. *)
  if slot_ty <> "ptr" then (slot_ty, r)
  else finish_ptr_merge ctx ~arm_tys:!arm_result_tys ~loaded:r
