(** LLVM emission: ADT structural-equality generation ([==]/[!=] on
    non-primitive types) plus the type-variable-substitution and
    equality-name-mangling helpers it needs.

    Wave 3 Task 5 (chunk 2) split: moved verbatim out of [llvm_emit.ml] —
    same discipline as the Wave 3 Task 3 [Llvm_ctx] split: whole-definition
    moves, no behavior change, fully-qualified references (no [open]).
    [apply_ty_subst] has no [ctx] dependency at all (pure [Tir.ty] rewrite)
    but is co-located here because [ensure_adt_eq_fn] is its only in-module
    caller; [llvm_data.ml]'s [resolve_ctor_fields] also needs it and calls
    [Llvm_eq.apply_ty_subst] (a forward reference from llvm_data → llvm_eq,
    not a cycle: llvm_eq never depends on llvm_data). *)

(** Apply a type-variable substitution to a TIR type. *)
let rec apply_ty_subst (subst : (string * Tir.ty) list) : Tir.ty -> Tir.ty = function
  | Tir.TVar n ->
    (match List.assoc_opt n subst with Some t -> t | None -> Tir.TVar n)
  | Tir.TCon (n, args) -> Tir.TCon (n, List.map (apply_ty_subst subst) args)
  | Tir.TFn (ps, r)    -> Tir.TFn (List.map (apply_ty_subst subst) ps, apply_ty_subst subst r)
  | Tir.TTuple ts      -> Tir.TTuple (List.map (apply_ty_subst subst) ts)
  | Tir.TPtr t         -> Tir.TPtr (apply_ty_subst subst t)
  | t -> t

(* ── ADT structural equality generation ─────────────────────────────── *)

(** An injective structural encoding for record helper identities. The old
    mangler flattens constructor/tuple boundaries and normalizes qualified
    names, so it cannot safely encode a record's nested field types. Counted
    lists and length-prefixed hex names retain those boundaries using only
    LLVM identifier characters. Field order is the TIR's canonical slot order. *)
let record_eq_key ty =
  let name s =
    string_of_int (String.length s) ^ "_" ^
    String.concat "" (List.init (String.length s)
      (fun i -> Printf.sprintf "%02x" (Char.code s.[i])))
  in
  let sequence encode xs =
    string_of_int (List.length xs) ^ "_" ^ String.concat "" (List.map encode xs)
  in
  let rec encode = function
    | Tir.TInt -> "i"
    | Tir.TFloat -> "d"
    | Tir.TBool -> "b"
    | Tir.TString -> "s"
    | Tir.TUnit -> "u"
    | Tir.TTuple ts -> "t" ^ sequence encode ts
    | Tir.TRecord fs -> "r" ^ sequence (fun (n, t) -> name n ^ encode t) fs
    | Tir.TCon (n, args) -> "c" ^ name n ^ sequence encode args
    | Tir.TFn (ps, r) -> "f" ^ sequence encode ps ^ encode r
    | Tir.TPtr t -> "p" ^ encode t
    | Tir.TVar n -> "v" ^ name n
  in
  "Rec$" ^ encode ty

(** Mangle a TIR type to a valid LLVM identifier fragment for equality function
    names.  [ensure_adt_eq_fn] memoizes helpers BY THIS NAME, so two types with
    different layouts must never mangle alike.  Records use [record_eq_key]
    (#1184).  Tuples carry their arity (#1171): without it
    [((Int, Int), Int, Int)] and [((Int, Int, Int), Int)] both read
    [Tup_Tup_Int_x_Int_x_Int_x_Int] and shared one helper (a wrong [true]
    natively).  Functions and raw pointers get their own forms instead of a
    shared "Ptr", so they stay distinct when they appear inside another
    type's name. *)
let rec mangle_ty_for_eq : Tir.ty -> string = function
  | Tir.TInt    -> "Int"
  | Tir.TFloat  -> "Float"
  | Tir.TBool   -> "Bool"
  | Tir.TString -> "String"
  | Tir.TUnit   -> "Unit"
  | Tir.TCon (n, [])   -> String.concat "_" (String.split_on_char '.' n)
  | Tir.TCon (n, args) ->
    let n' = String.concat "_" (String.split_on_char '.' n) in
    n' ^ "_" ^ String.concat "_" (List.map mangle_ty_for_eq args)
  | Tir.TRecord _ as ty -> record_eq_key ty
  | Tir.TVar _   -> "Any"
  | Tir.TTuple ts ->
    Printf.sprintf "Tup%d_" (List.length ts)
    ^ String.concat "_x_" (List.map mangle_ty_for_eq ts)
  | Tir.TFn (ps, r) ->
    Printf.sprintf "Fn%d_" (List.length ps)
    ^ String.concat "_x_" (List.map mangle_ty_for_eq (ps @ [r]))
  | Tir.TPtr t   -> "Ptr_" ^ mangle_ty_for_eq t

(** wasm32: the Ints two slot words [a] and [b] stand for (either may be a
    box, [Llvm_builtins.wasm32_int_slot_helpers]). *)
let wasm32_untag_pair frsh e (a : string) (b : string) : string * string =
  let ia = frsh "fia" and ib = frsh "fib" in
  e (Printf.sprintf "%s = call i64 @march_wasm_untag_int(ptr %s)" ia a);
  e (Printf.sprintf "%s = call i64 @march_wasm_untag_int(ptr %s)" ib b);
  ia, ib

(** LLVM load type for an ADT field: i64 for scalar types, double for float, ptr for heap. *)
let field_load_llty : Tir.ty -> string = function
  | Tir.TInt | Tir.TBool | Tir.TUnit -> "i64"
  | Tir.TFloat -> "double"
  | _ -> "ptr"

(** [TCon (type_name, ty_args)] as the structural [TRecord] it names, when
    [type_name] is a nominal record of this module (or names exactly one by
    its short name, [Kind.record_fields_short]) whose type arguments can be
    substituted: its declared parameters are known
    ([Lower_types.record_type_params]), or it is not generic.  [None]
    otherwise, which keeps the caller's previous fallback. *)
let nominal_record_ty (ctx : Llvm_ctx.ctx) (type_name : string) (ty_args : Tir.ty list)
  : Tir.ty option =
  let fields =
    match Kind.record_fields ctx.Llvm_ctx.k_table type_name with
    | Some fs -> Some fs
    | None -> Kind.record_fields_short ctx.Llvm_ctx.k_table type_name
  in
  match fields with
  | None -> None
  | Some fs ->
    let subst =
      if ty_args = [] then Some []
      else
        match Hashtbl.find_opt Lower_types.record_type_params type_name with
        | Some ps when List.length ps = List.length ty_args -> Some (List.combine ps ty_args)
        | _ -> None
    in
    (match subst with
     | None -> None
     | Some subst ->
       let fs = List.map (fun (n, t) -> (n, apply_ty_subst subst t)) fs in
       Some (Tir.TRecord (List.sort (fun (a, _) (b, _) -> String.compare a b) fs)))

(** Ensure a structural equality function for [ty] exists in [ctx.extra_fns].
    Returns Some llvm_fn_name (without @) or None if generation is not possible.
    Registers the name before generating the body so recursive types (e.g. List)
    terminate: the recursive field simply emits a call to the function being built
    (or, for a constructor's last field, a branch back to its top; see [back_edges]). *)
let rec ensure_adt_eq_fn (ctx : Llvm_ctx.ctx) (ty : Tir.ty) : string option =
  match ty with
  | Tir.TCon ("Atom", []) -> None  (* Atoms stored as i64, not heap ptrs *)
  | Tir.TCon (type_name, ty_args) when nominal_record_ty ctx type_name ty_args <> None ->
    (* A nominal record named by its type (`Cell(String)`, the payload of a
       newtype `Wrap(Cell(a))`): it is a single-layout record cell, so compare
       it as the structural record it names.  It used to reach the variant
       path below, find no constructors, and leave the caller with
       [march_poly_eq], a pointer comparison for records. *)
    ensure_adt_eq_fn ctx (Option.get (nominal_record_ty ctx type_name ty_args))
  | Tir.TCon (type_name, ty_args) ->
    let fn_name = "__march_eq_" ^ mangle_ty_for_eq ty in
    if Hashtbl.mem ctx.Llvm_ctx.emitted_eq_fns fn_name then Some fn_name
    else begin
      (* Newtype-repr types (exactly one ctor with exactly one non-Float field)
         have NO wrapper cell: the value IS its raw payload — a heap pointer for
         String/Boxed-ADT/tuple/record payloads, a tagged immediate for Int/Bool.
         The generic Boxed strategy's tag load at [payload+8] and field load at
         [payload+16] would read INTO the payload's own heap layout (garbage),
         so [==] silently returned wrong answers (a String-payload Newtype
         compared unequal to itself; a Boxed-ADT-payload Newtype compared two
         distinct values equal).  Mirror the Niche arm: compare the operands
         directly per the payload's own repr.  Checked before niche detection —
         the shapes are mutually exclusive (Newtype = 1 ctor, Niche = 2 ctors) —
         and [repr_of_ty] already routes Float-payload single-ctor types to
         Boxed (float bits can't be tagged), so those still take the Boxed arm,
         which is correct for them (they DO carry a real heap header). *)
      let newtype_payload_opt =
        match Kind.repr_of ctx.Llvm_ctx.k_table ty with
        | Kind.Newtype raw_payload ->
          (* [raw_payload] is the field type as written in the typedef — a
             [TVar] for a generic newtype (e.g. [Wrap(a)] applied to [Int]).
             Substitute the concrete type args, exactly as the Boxed arm does. *)
          let subst =
            match Hashtbl.find_opt ctx.Llvm_ctx.type_params type_name with
            | Some ps when List.length ps = List.length ty_args ->
              List.combine ps ty_args
            | _ -> []
          in
          Some (apply_ty_subst subst raw_payload)
        | _ -> None
      in
      (* Niche-encoded Option types (None=null, Some(x)=x in a ptr slot) must NOT
         use the normal tag-at-offset-8 strategy — there is no heap header.
         Detect niche shape early and emit a null-check equality instead. *)
      let niche_payload_opt =
        if Kind.is_niche_shaped ctx.Llvm_ctx.k_table type_name then
          match ty_args with
          | [p] when Kind.niche_payload_ok ctx.Llvm_ctx.k_table p -> Some p
          | [p] when (match p with Tir.TVar _ -> true | _ -> false) ->
            (* Abstract (erased) payload — e.g. Option(Any) from record_get.
               EAlloc and emit_case both niche-encode a niche-shaped type applied
               to a type variable (None=null, Some(x)=x; see emit_case's
               "abstract-arg niche path"), so the eq fn MUST use the null-check
               strategy too.  The boxed path would load a ctor tag at offset 8 and
               dereference the null None value (or a tagged-scalar Some) → SIGSEGV
               (crash observed as __march_eq_Option_Any @ 0x8).  The both-Some arm
               below falls back to a raw pointer compare for the un-eq-able
               erased payload — safe, though only pointer-identity precise. *)
            Some p
          | _ -> None
        else None
      in
      (* Repr audit hook — the equality function is a third commitment site
         (after alloc and match); record which strategy it picks. *)
      Llvm_ctx.repr_audit_record ~ty:type_name
        ~payload:(match ty_args with
          | [] -> "?"
          | _ -> String.concat "," (List.map mangle_ty_for_eq ty_args))
        ~family:(if newtype_payload_opt <> None then "Newtype"
                 else if niche_payload_opt <> None then "Niche" else "Boxed")
        ~site:("eq:" ^ fn_name);
      match newtype_payload_opt with
      | Some payload_ty ->
        (* The operands ARE the raw payloads (no unwrapping cell).  Compare them
           directly per the payload's repr — no tag/field offset loads. *)
        Hashtbl.add ctx.Llvm_ctx.emitted_eq_fns fn_name ();
        let buf = Buffer.create 256 in
        let ctr = ref 0 in
        let frsh pfx = incr ctr; Printf.sprintf "%%%s%d" pfx !ctr in
        let e ln = Buffer.add_string buf ("  " ^ ln ^ "\n") in
        Buffer.add_string buf
          (Printf.sprintf "\ndefine %si64 @%s(ptr %%a, ptr %%b) {\n" (Llvm_ctx.session_helper_linkage ctx) fn_name);
        Buffer.add_string buf "entry:\n";
        let ok = frsh "ok" in
        (match payload_ty with
         | Tir.TString ->
           e (Printf.sprintf "%s = call i64 @march_string_eq(ptr %%a, ptr %%b)" ok)
         | Tir.TFloat ->
           (* A Newtype-over-Float only reaches here via a generic newtype
              instantiated at Float (non-generic Float newtypes are Boxed).  The
              raw double bits live in the ptr slot — reinterpret and compare. *)
           let pa = frsh "pa" in let pb = frsh "pb" in
           e (Printf.sprintf "%s = ptrtoint ptr %%a to i64" pa);
           e (Printf.sprintf "%s = ptrtoint ptr %%b to i64" pb);
           let da = frsh "da" in let db = frsh "db" in
           e (Printf.sprintf "%s = bitcast i64 %s to double" da pa);
           e (Printf.sprintf "%s = bitcast i64 %s to double" db pb);
           let c = frsh "c" in
           e (Printf.sprintf "%s = fcmp oeq double %s, %s" c da db);
           e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
         | _ when Kind.payload_needs_tag ctx.Llvm_ctx.k_table payload_ty ->
           (* Tagged scalar (Int/Bool, or a newtype over one) in a ptr slot:
              compare the raw tagged bits. *)
           let pa, pb =
             if ctx.Llvm_ctx.wasm32 then
               (* wasm32: either word may be an Int box
                  ([Llvm_builtins.wasm32_int_slot_helpers]). *)
               wasm32_untag_pair frsh e "%a" "%b"
             else begin
               let pa = frsh "pa" in let pb = frsh "pb" in
               e (Printf.sprintf "%s = ptrtoint ptr %%a to i64" pa);
               e (Printf.sprintf "%s = ptrtoint ptr %%b to i64" pb);
               pa, pb
             end in
           let c = frsh "c" in
           e (Printf.sprintf "%s = icmp eq i64 %s, %s" c pa pb);
           e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
         | _ ->
           (* Heap payload (Boxed ADT / tuple / record, or a nested Newtype):
              the operands are the payload's own heap pointers, so recurse into
              its structural equality and call it on them directly.  If no eq
              fn is derivable (an erased [TVar] payload), fall back to
              [march_poly_eq] — the runtime-shape-dispatched comparison the
              top-level [==] site uses for polymorphic operands (strings by
              content, immediates by value) — not a pointer-identity compare. *)
           (match ensure_adt_eq_fn ctx payload_ty with
            | Some fn ->
              e (Printf.sprintf "%s = call i64 @%s(ptr %%a, ptr %%b)" ok fn)
            | None ->
              e (Printf.sprintf "%s = call i64 @march_poly_eq(ptr %%a, ptr %%b)" ok)));
        e (Printf.sprintf "ret i64 %s" ok);
        Buffer.add_string buf "}\n";
        Buffer.add_buffer ctx.Llvm_ctx.extra_fns buf;
        Some fn_name
      | None ->
      match niche_payload_opt with
      | Some payload_ty ->
        Hashtbl.add ctx.Llvm_ctx.emitted_eq_fns fn_name ();
        let buf = Buffer.create 256 in
        let ctr = ref 0 in let blk = ref 0 in
        let frsh pfx = incr ctr; Printf.sprintf "%%%s%d" pfx !ctr in
        let flbl pfx = incr blk; Printf.sprintf "%s%d" pfx !blk in
        let e ln  = Buffer.add_string buf ("  " ^ ln ^ "\n") in
        let lbl l = Buffer.add_string buf (l ^ ":\n") in
        let lbl_anull        = flbl "nq_anull" in
        let lbl_anonnull     = flbl "nq_asome" in
        let lbl_both_nonnull = flbl "nq_both" in
        let lbl_not_eq       = flbl "nq_neq" in
        let lbl_eq           = flbl "nq_eq" in
        Buffer.add_string buf (Printf.sprintf "\ndefine %si64 @%s(ptr %%a, ptr %%b) {\n" (Llvm_ctx.session_helper_linkage ctx) fn_name);
        Buffer.add_string buf "entry:\n";
        let anc = frsh "anc" in
        e (Printf.sprintf "%s = icmp eq ptr %%a, null" anc);
        e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" anc lbl_anull lbl_anonnull);
        (* a == null (None): equal iff b is also null *)
        lbl lbl_anull;
        let bnc1 = frsh "bnc" in
        e (Printf.sprintf "%s = icmp eq ptr %%b, null" bnc1);
        e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" bnc1 lbl_eq lbl_not_eq);
        (* a != null (Some): not equal if b == null *)
        lbl lbl_anonnull;
        let bnc2 = frsh "bnc" in
        e (Printf.sprintf "%s = icmp eq ptr %%b, null" bnc2);
        e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" bnc2 lbl_not_eq lbl_both_nonnull);
        (* Both non-null (both Some): compare payloads *)
        lbl lbl_both_nonnull;
        let ok = frsh "ok" in
        (match payload_ty with
         | Tir.TString ->
           e (Printf.sprintf "%s = call i64 @march_string_eq(ptr %%a, ptr %%b)" ok)
         | _ when Kind.payload_needs_tag ctx.Llvm_ctx.k_table payload_ty ->
           (* Tagged scalar (Int/Bool) in ptr slot: compare raw tagged bits *)
           let pa, pb =
             if ctx.Llvm_ctx.wasm32 then
               (* wasm32: either word may be an Int box
                  ([Llvm_builtins.wasm32_int_slot_helpers]). *)
               wasm32_untag_pair frsh e "%a" "%b"
             else begin
               let pa = frsh "pa" in let pb = frsh "pb" in
               e (Printf.sprintf "%s = ptrtoint ptr %%a to i64" pa);
               e (Printf.sprintf "%s = ptrtoint ptr %%b to i64" pb);
               pa, pb
             end in
           let c = frsh "c" in
           e (Printf.sprintf "%s = icmp eq i64 %s, %s" c pa pb);
           e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
         | _ ->
           (match ensure_adt_eq_fn ctx payload_ty with
            | Some fn ->
              e (Printf.sprintf "%s = call i64 @%s(ptr %%a, ptr %%b)" ok fn)
            | None ->
              let pa = frsh "pa" in let pb = frsh "pb" in
              e (Printf.sprintf "%s = ptrtoint ptr %%a to i64" pa);
              e (Printf.sprintf "%s = ptrtoint ptr %%b to i64" pb);
              let c = frsh "c" in
              e (Printf.sprintf "%s = icmp eq i64 %s, %s" c pa pb);
              e (Printf.sprintf "%s = zext i1 %s to i64" ok c)));
        let oki = frsh "oki" in
        e (Printf.sprintf "%s = icmp ne i64 %s, 0" oki ok);
        e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" oki lbl_eq lbl_not_eq);
        lbl lbl_eq;     e "ret i64 1";
        lbl lbl_not_eq; e "ret i64 0";
        Buffer.add_string buf "}\n";
        Buffer.add_buffer ctx.Llvm_ctx.extra_fns buf;
        Some fn_name
      | None ->
      (* Resolve [type_name] against ctor_info's type-qualified keys
         ("TypePath.CtorName").  TDVariant names from imported modules are
         module-qualified ("Ast.Expr") while the TCon at a use site may carry
         the short name ("Expr") — or vice versa.  Collect every type path
         matching exactly or by dot-suffix.  When several types share the
         short name (e.g. "SortDir" -> Ast.SortDir and DataFrame.SortDir) we
         can still generate a correct comparison if their per-tag field
         layouts agree on common tags: tags are contiguous from 0, so the
         candidate with the most constructors covers every tag any operand
         can carry.  Genuinely conflicting layouts (e.g. "Query" ->
         Ast.Query(QueryFields) vs Depot.Query.Query's 8-field DQuery)
         return None and the caller falls back.
         NOTE: memoization in emitted_eq_fns must only happen once we commit
         to generating a body — registering before the ctor lookup made later
         requests return Some for a function that was never defined. *)
      let split_type_path key =
        match String.rindex_opt key '.' with
        | None -> None
        | Some i -> Some (String.sub key 0 i)
      in
      let ends_with_seg ~seg s =
        let ls = String.length s and lx = String.length seg in
        ls > lx + 1 && String.sub s (ls - lx - 1) (lx + 1) = "." ^ seg
      in
      let candidate_paths = Hashtbl.fold (fun key _ acc ->
          match split_type_path key with
          | Some tp when tp = type_name || ends_with_seg ~seg:type_name tp ->
            if List.mem tp acc then acc else tp :: acc
          | _ -> acc
        ) ctx.Llvm_ctx.ctor_info []
      in
      let ctors_of tp =
        let prefix = tp ^ "." in
        Hashtbl.fold (fun key entry acc ->
          if String.length key > String.length prefix &&
             String.sub key 0 (String.length prefix) = prefix &&
             not (String.contains
                    (String.sub key (String.length prefix)
                       (String.length key - String.length prefix)) '.')
          then
            let cn = String.sub key (String.length prefix)
                       (String.length key - String.length prefix) in
            (entry.Llvm_ctx.ce_tag, cn, entry.Llvm_ctx.ce_fields) :: acc
          else acc
        ) ctx.Llvm_ctx.ctor_info []
      in
      let resolved =
        match candidate_paths with
        | [] -> None
        | [tp] -> Some (tp, ctors_of tp)
        | tps ->
          (* Multiple candidate declaring paths for one short name means this
             short name is in the collision set (>=2 distinct qualified
             TDVariant names share it — see [Collision_set.compute]): a
             single-declaration type can never produce more than one match
             here. Since [Llvm_toplevel.build_ctor_info]'s collision arm
             gives every colliding type's constructors a GLOBALLY-unique
             [ce_tag] (a dedicated counter, never reused across candidates),
             no two candidates' tags can ever coincide — so it is always safe
             to union every candidate's ctors into one switch table: each
             tag uniquely identifies both the declaring type and the
             constructor.
             Before Task 1 this used to pick only the largest candidate and
             required every other candidate's ctors to match its layout on
             common TAG NUMBERS (tags were per-type 0-based, so two
             candidates' tags could coincidentally collide, e.g. both
             declaring a nullary ctor at tag 0) — that subsumption check was
             a safety net against tag-number aliasing across candidates. With
             tags now globally unique the aliasing risk that check guarded
             against no longer exists, and the check instead incorrectly
             rejected same-ctor-name colliders whose tags (correctly) no
             longer overlap (e.g. two same-short-name types both declaring
             `AeNorth`), silently falling back to pointer-identity-ish
             [march_poly_compare] (which treats any two distinct non-string/
             float heap cells as equal — a real `==` miscompile). *)
          let all = List.map (fun tp -> (tp, ctors_of tp)) tps in
          let union_ctors = List.concat_map snd all in
          (* Representative type name = the first candidate (order is not
             semantically load-bearing).  This assumes all colliding candidates
             share the same type-parameter arity — true for every current
             colliding fixture (all monomorphic ADTs); a set mixing e.g. a
             nullary and a unary same-short-name type would need rep_tp chosen
             per the use-site's instantiation instead. *)
          let rep_tp = fst (List.hd all) in
          Some (rep_tp, union_ctors)
      in
      match resolved with
      | None -> None
      | Some (_, []) -> None
      | Some (resolved_name, ctors) ->
      Hashtbl.add ctx.Llvm_ctx.emitted_eq_fns fn_name ();
      let subst =
        match Hashtbl.find_opt ctx.Llvm_ctx.type_params resolved_name with
        | Some ps when List.length ps = List.length ty_args -> List.combine ps ty_args
        | _ ->
          (match Hashtbl.find_opt ctx.Llvm_ctx.type_params type_name with
           | Some ps when List.length ps = List.length ty_args -> List.combine ps ty_args
           | _ -> [])
      in
      begin
        let ctors = List.sort (fun (a,_,_) (b,_,_) -> compare a b) ctors in
        let buf = Buffer.create 512 in
        let ctr = ref 0 in let blk = ref 0 in
        let frsh pfx = incr ctr; Printf.sprintf "%%%s%d" pfx !ctr in
        let flbl pfx = incr blk; Printf.sprintf "%s%d" pfx !blk in
        let e ln  = Buffer.add_string buf ("  " ^ ln ^ "\n") in
        let lbl l = Buffer.add_string buf (l ^ ":\n") in
        let lbl_eq     = flbl "is_eq" in
        let lbl_not_eq = flbl "not_eq" in
        let lbl_same   = flbl "same_tag" in
        (* A constructor whose LAST field has this same type (a list's tail)
           is not compared by a recursive call, which overflowed the stack on
           long lists: its block jumps back to [eq_top] with the two tails as
           the new [%a]/[%b].  [back_edges] collects those (block, tail a,
           tail b) triples while the body is written to [buf]; the header,
           with the phis when there are any, is written last.  A loop, not
           [musttail], which the wasm target may not support.  Recursion
           through any other field (a tree's left child) stays a call. *)
        let back_edges = ref [] in
        (* Degenerate-value guard.  A value of this type may arrive in the
           ERASED niche encoding (None = null, Some(x) = x raw / low-bit
           tagged) when it crossed an erased boundary — record_get,
           record_entries, a generic helper — even though the CONCRETE type is
           boxed (e.g. Option(Float)).  The boxed strategy's unconditional
           tag load at [v+8] then derefs null / a tagged immediate → SIGSEGV
           (__march_eq_Option_Float @ 0x8, depot "Float type default in
           blank").  Guard: pointer-equal → eq; null vs heap-cell → compare
           the cell's tag against the NULLARY ctor (null IS the niche nullary);
           any low-bit-tagged immediate (≠ per ptr-eq) → not_eq.  Residual
           (documented): a niche Some carrying EVEN non-ptr float bits still
           tag-loads garbage — fixed only by a uniform Option encoding. *)
        let nullary_tag =
          List.fold_left (fun acc (tag, _, flds) ->
            match acc, flds with None, [] -> Some tag | _ -> acc) None ctors
        in
        let lbl_boxed  = flbl "eq_boxed" in
        let lbl_chka   = flbl "eq_chka" in
        let lbl_chkb   = flbl "eq_chkb" in
        let lbl_chkodd = flbl "eq_chkodd" in
        let peq = frsh "peq" in
        e (Printf.sprintf "%s = icmp eq ptr %%a, %%b" peq);
        e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" peq lbl_eq lbl_chka);
        lbl lbl_chka;
        let ai = frsh "ai" in let bi = frsh "bi" in
        e (Printf.sprintf "%s = ptrtoint ptr %%a to i64" ai);
        e (Printf.sprintf "%s = ptrtoint ptr %%b to i64" bi);
        let emit_null_arm ~null_lbl ~other_i ~other_ptr ~next_lbl =
          let anull = frsh "isnull" in
          e (Printf.sprintf "%s = icmp eq i64 %s, 0"
               anull (if other_ptr = "%b" then ai else bi));
          e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" anull null_lbl next_lbl);
          lbl null_lbl;
          (match nullary_tag with
           | None -> e (Printf.sprintf "br label %%%s" lbl_not_eq)
           | Some ntag ->
             let odd = frsh "odd" in
             e (Printf.sprintf "%s = trunc i64 %s to i1" odd other_i);
             let tagl = flbl "eq_nulltag" in
             e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" odd lbl_not_eq tagl);
             lbl tagl;
             let tp = frsh "ntp" in let tv = frsh "ntv" in
             e (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 8" tp other_ptr);
             e (Printf.sprintf "%s = load i32, ptr %s, align 4" tv tp);
             let c = frsh "ntc" in
             e (Printf.sprintf "%s = icmp eq i32 %s, %d" c tv ntag);
             e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" c lbl_eq lbl_not_eq))
        in
        let anull_lbl = flbl "eq_anull" in
        emit_null_arm ~null_lbl:anull_lbl ~other_i:bi ~other_ptr:"%b" ~next_lbl:lbl_chkb;
        lbl lbl_chkb;
        let bnull_lbl = flbl "eq_bnull" in
        emit_null_arm ~null_lbl:bnull_lbl ~other_i:ai ~other_ptr:"%a" ~next_lbl:lbl_chkodd;
        lbl lbl_chkodd;
        let aodd = frsh "aodd" in let bodd = frsh "bodd" in
        e (Printf.sprintf "%s = trunc i64 %s to i1" aodd ai);
        e (Printf.sprintf "%s = trunc i64 %s to i1" bodd bi);
        let anyodd = frsh "anyodd" in
        e (Printf.sprintf "%s = or i1 %s, %s" anyodd aodd bodd);
        e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" anyodd lbl_not_eq lbl_boxed);
        lbl lbl_boxed;
        let tgpa = frsh "tgpa" in let tgpb = frsh "tgpb" in
        let taga = frsh "taga" in let tagb = frsh "tagb" in
        e (Printf.sprintf "%s = getelementptr i8, ptr %%a, i64 8" tgpa);
        e (Printf.sprintf "%s = load i32, ptr %s, align 4" taga tgpa);
        e (Printf.sprintf "%s = getelementptr i8, ptr %%b, i64 8" tgpb);
        e (Printf.sprintf "%s = load i32, ptr %s, align 4" tagb tgpb);
        let tc = frsh "tc" in
        e (Printf.sprintf "%s = icmp eq i32 %s, %s" tc taga tagb);
        e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" tc lbl_same lbl_not_eq);
        lbl lbl_same;
        let tag_lbls = List.map (fun (tag, cn, _) ->
          let l = flbl (Printf.sprintf "t%d_%s" tag
                    (String.concat "_" (String.split_on_char '.' cn))) in
          (tag, l)
        ) ctors in
        let sw_cases = List.map2 (fun (tag, tl) _ ->
          Printf.sprintf "i32 %d, label %%%s" tag tl
        ) tag_lbls ctors in
        e (Printf.sprintf "switch i32 %s, label %%%s [\n    %s\n  ]"
             taga lbl_not_eq (String.concat "\n    " sw_cases));
        (* Per-constructor field comparison blocks *)
        List.iter2 (fun (_, tl) (_, _, raw_flds) ->
          lbl tl;
          let flds = List.map (apply_ty_subst subst) raw_flds in
          let nf = List.length flds in
          if nf = 0 then
            e (Printf.sprintf "br label %%%s" lbl_eq)
          else begin
            (* Continuation labels for fields 1..nf-1 (field 0 runs in tag block). *)
            let cont_lbls = Array.init nf (fun i ->
              if i = 0 then tl else flbl (Printf.sprintf "f%d" i)
            ) in
            (* A field's SLOT type comes from the type as DECLARED on the
               constructor, not from the concrete type this instantiation
               substitutes in — that is what the construction side uses
               (the EAlloc boxed arm takes [llvm_ty] of [entry.ce_fields],
               which are the declared types).  For a GENERIC declared field
               (e.g. Option's [Some(a)]) the slot is [ptr], so a Float
               payload was BOXED into a march_alloc_float cell on the way in;
               loading that slot as a raw [double] compares the two box
               POINTERS instead of the values, so two equal floats from
               distinct boxes always compared unequal
               (record_get(r,k) == Some(0.5) was false compiled, true
               interpreted — depot's "Float type default in blank").
               Int/Bool are unaffected: their generic-slot form is the
               low-bit tag, which is a bijection, so comparing tagged values
               is still correct.  A field declared CONCRETE Float keeps the
               inline-double slot it is built with — that path is pinned by
               test/native/float_generic_field_abi and must not change. *)
            let raw_arr = Array.of_list raw_flds in
            List.iteri (fun fi fty ->
              if fi > 0 then lbl cont_lbls.(fi);
              let off = 16 + fi * 8 in
              let boxed_float =
                fty = Tir.TFloat
                && fi < Array.length raw_arr
                && field_load_llty raw_arr.(fi) = "ptr"
              in
              (* wasm32: an Int in a generic slot may be a box
                 ([Llvm_builtins.wasm32_int_slot_helpers]), so compare the
                 Ints, not the slot words. *)
              let boxed_int =
                ctx.Llvm_ctx.wasm32 && fty = Tir.TInt
                && fi < Array.length raw_arr
                && field_load_llty raw_arr.(fi) = "ptr"
              in
              let llt = if boxed_float || boxed_int then "ptr" else field_load_llty fty in
              let fgpa = frsh "fgpa" in let fgpb = frsh "fgpb" in
              let fva  = frsh "fva"  in let fvb  = frsh "fvb"  in
              e (Printf.sprintf "%s = getelementptr i8, ptr %%a, i64 %d" fgpa off);
              e (Printf.sprintf "%s = load %s, ptr %s, align 8" fva llt fgpa);
              e (Printf.sprintf "%s = getelementptr i8, ptr %%b, i64 %d" fgpb off);
              e (Printf.sprintf "%s = load %s, ptr %s, align 8" fvb llt fgpb);
              let fva, fvb =
                if boxed_int then wasm32_untag_pair frsh e fva fvb else fva, fvb in
              let self_tail =
                fi = nf - 1
                && (match fty with
                    | Tir.TCon _ -> ensure_adt_eq_fn ctx fty = Some fn_name
                    | _ -> false)
              in
              if self_tail then begin
                back_edges := (cont_lbls.(fi), fva, fvb) :: !back_edges;
                e "br label %eq_top"
              end else begin
                let ok = frsh "ok" in
                (match fty with
                 | Tir.TInt | Tir.TBool | Tir.TUnit ->
                   let c = frsh "c" in
                   e (Printf.sprintf "%s = icmp eq i64 %s, %s" c fva fvb);
                   e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
                 | Tir.TFloat when boxed_float ->
                   let da = frsh "da" in let db = frsh "db" in
                   e (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" da fva);
                   e (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" db fvb);
                   let c = frsh "c" in
                   e (Printf.sprintf "%s = fcmp oeq double %s, %s" c da db);
                   e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
                 | Tir.TFloat ->
                   let c = frsh "c" in
                   e (Printf.sprintf "%s = fcmp oeq double %s, %s" c fva fvb);
                   e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
                 | Tir.TString ->
                   e (Printf.sprintf "%s = call i64 @march_string_eq(ptr %s, ptr %s)" ok fva fvb)
                 | Tir.TCon _ | Tir.TTuple _ | Tir.TRecord _ ->
                   (match ensure_adt_eq_fn ctx fty with
                    | Some fen ->
                      e (Printf.sprintf "%s = call i64 @%s(ptr %s, ptr %s)" ok fen fva fvb)
                    | None ->
                      (* No eq fn derivable (e.g. an opaque builtin type
                         constructor with no March-level [type] declaration,
                         like Task/Pid/WorkPool) — fall back to
                         [march_poly_eq], same as the [TVar] arm just below,
                         instead of raw pointer identity. *)
                      e (Printf.sprintf "%s = call i64 @march_poly_eq(ptr %s, ptr %s)" ok fva fvb))
                 | _ ->
                   (* Generic (TVar) field: the static type gives no comparison
                      strategy, so dispatch on the runtime shape via march_poly_eq
                      (immediates by value, heap strings by content).  A plain
                      pointer compare here broke structural equality for generic
                      containers of strings, e.g. List(a) where a is a String at
                      runtime — `["10"] == ["10"]` from distinct allocations. *)
                   e (Printf.sprintf "%s = call i64 @march_poly_eq(ptr %s, ptr %s)" ok fva fvb));
                let oki = frsh "oki" in
                e (Printf.sprintf "%s = icmp ne i64 %s, 0" oki ok);
                let nxt = if fi = nf - 1 then lbl_eq else cont_lbls.(fi + 1) in
                e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" oki nxt lbl_not_eq)
              end
            ) flds
          end
        ) tag_lbls ctors;
        lbl lbl_eq;     e "ret i64 1";
        lbl lbl_not_eq; e "ret i64 0";
        Buffer.add_string buf "}\n";
        let linkage = Llvm_ctx.session_helper_linkage ctx in
        let hdr = Buffer.create 256 in
        (match List.rev !back_edges with
         | [] ->
           Buffer.add_string hdr
             (Printf.sprintf "\ndefine %si64 @%s(ptr %%a, ptr %%b) {\nentry:\n" linkage fn_name)
         | edges ->
           let phi arg pick =
             String.concat ", "
               (Printf.sprintf "[ %s, %%entry ]" arg
                :: List.map (fun ((l, _, _) as ed) ->
                     Printf.sprintf "[ %s, %%%s ]" (pick ed) l) edges)
           in
           Buffer.add_string hdr
             (Printf.sprintf "\ndefine %si64 @%s(ptr %%a.arg, ptr %%b.arg) {\n" linkage fn_name);
           Buffer.add_string hdr "entry:\n  br label %eq_top\neq_top:\n";
           Buffer.add_string hdr
             (Printf.sprintf "  %%a = phi ptr %s\n" (phi "%a.arg" (fun (_, a, _) -> a)));
           Buffer.add_string hdr
             (Printf.sprintf "  %%b = phi ptr %s\n" (phi "%b.arg" (fun (_, _, b) -> b))));
        Buffer.add_buffer ctx.Llvm_ctx.extra_fns hdr;
        Buffer.add_buffer ctx.Llvm_ctx.extra_fns buf;
        Some fn_name
      end
    end
  (* Tuples and records: single-layout heap cells (tag 0) — compare fields
     element-wise with short-circuiting.  Without this, == on tuple/record
     operands fell back to pointer comparison, so e.g.
     List.member(record_entries(r), ("age", 30)) was always false natively. *)
  | Tir.TTuple _ | Tir.TRecord _ ->
    let flds = (match ty with
      | Tir.TTuple tys -> tys
      | Tir.TRecord fields -> List.map snd fields   (* sorted by name = slot order *)
      | _ -> []) in
    let fn_name = "__march_eq_" ^ mangle_ty_for_eq ty in
    if Hashtbl.mem ctx.Llvm_ctx.emitted_eq_fns fn_name then Some fn_name
    else begin
      Hashtbl.add ctx.Llvm_ctx.emitted_eq_fns fn_name ();
      let buf = Buffer.create 256 in
      let ctr = ref 0 in let blk = ref 0 in
      let frsh pfx = incr ctr; Printf.sprintf "%%%s%d" pfx !ctr in
      let flbl pfx = incr blk; Printf.sprintf "%s%d" pfx !blk in
      let e ln  = Buffer.add_string buf ("  " ^ ln ^ "\n") in
      let lbl l = Buffer.add_string buf (l ^ ":\n") in
      let lbl_eq     = flbl "is_eq" in
      let lbl_not_eq = flbl "not_eq" in
      Buffer.add_string buf (Printf.sprintf "\ndefine %si64 @%s(ptr %%a, ptr %%b) {\n" (Llvm_ctx.session_helper_linkage ctx) fn_name);
      Buffer.add_string buf "entry:\n";
      let nf = List.length flds in
      if nf = 0 then
        e (Printf.sprintf "br label %%%s" lbl_eq)
      else begin
        let cont_lbls = Array.init nf (fun i ->
          if i = 0 then "" else flbl (Printf.sprintf "f%d" i)) in
        (* A TUPLE slot is uniform ([Llvm_emit_data.emit_tuple]): an Int is
           tagged, a Float BOXED.  Loading that Float slot as a raw double
           compared the two box pointers, so `(1, 2.5) == (1, 2.5)` was false
           compiled.  A record stores a Float inline, at its value type. *)
        let is_tuple = match ty with Tir.TTuple _ -> true | _ -> false in
        List.iteri (fun fi fty ->
          if fi > 0 then lbl cont_lbls.(fi);
          let off = 16 + fi * 8 in
          let boxed_float = is_tuple && fty = Tir.TFloat in
          (* wasm32: a tuple's Int may be a box
             ([Llvm_builtins.wasm32_int_slot_helpers]). *)
          let boxed_int = is_tuple && ctx.Llvm_ctx.wasm32 && fty = Tir.TInt in
          let llt = if boxed_float || boxed_int then "ptr" else field_load_llty fty in
          let fgpa = frsh "fgpa" in let fgpb = frsh "fgpb" in
          let fva  = frsh "fva"  in let fvb  = frsh "fvb"  in
          e (Printf.sprintf "%s = getelementptr i8, ptr %%a, i64 %d" fgpa off);
          e (Printf.sprintf "%s = load %s, ptr %s, align 8" fva llt fgpa);
          e (Printf.sprintf "%s = getelementptr i8, ptr %%b, i64 %d" fgpb off);
          e (Printf.sprintf "%s = load %s, ptr %s, align 8" fvb llt fgpb);
          let fva, fvb =
            if boxed_int then wasm32_untag_pair frsh e fva fvb else fva, fvb in
          let ok = frsh "ok" in
          (match fty with
           | Tir.TInt | Tir.TBool | Tir.TUnit ->
             let c = frsh "c" in
             e (Printf.sprintf "%s = icmp eq i64 %s, %s" c fva fvb);
             e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
           | Tir.TCon ("Atom", []) when ctx.Llvm_ctx.shape_meta ->
             (* An atom field: a nullary hash or a payload-atom cell. *)
             e (Printf.sprintf "%s = call i64 @march_atom_eq(ptr %s, ptr %s)" ok fva fvb)
           | Tir.TFloat when boxed_float ->
             let da = frsh "da" in let db = frsh "db" in
             e (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" da fva);
             e (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" db fvb);
             let c = frsh "c" in
             e (Printf.sprintf "%s = fcmp oeq double %s, %s" c da db);
             e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
           | Tir.TFloat ->
             let c = frsh "c" in
             e (Printf.sprintf "%s = fcmp oeq double %s, %s" c fva fvb);
             e (Printf.sprintf "%s = zext i1 %s to i64" ok c)
           | Tir.TString ->
             e (Printf.sprintf "%s = call i64 @march_string_eq(ptr %s, ptr %s)" ok fva fvb)
           | Tir.TCon _ | Tir.TTuple _ | Tir.TRecord _ ->
             (match ensure_adt_eq_fn ctx fty with
              | Some fen ->
                e (Printf.sprintf "%s = call i64 @%s(ptr %s, ptr %s)" ok fen fva fvb)
              | None ->
                let pa = frsh "pa" in let pb = frsh "pb" in
                e (Printf.sprintf "%s = ptrtoint ptr %s to i64" pa fva);
                e (Printf.sprintf "%s = ptrtoint ptr %s to i64" pb fvb);
                let c = frsh "c" in
                e (Printf.sprintf "%s = icmp eq i64 %s, %s" c pa pb);
                e (Printf.sprintf "%s = zext i1 %s to i64" ok c))
           | _ ->
             (* Generic (TVar) slot: compare by runtime shape, as the ADT
                path does; pointer identity made `(k, v) == (k, v)` false
                for a string or boxed value from two allocations. *)
             e (Printf.sprintf "%s = call i64 @march_poly_eq(ptr %s, ptr %s)" ok fva fvb));
          let oki = frsh "oki" in
          e (Printf.sprintf "%s = icmp ne i64 %s, 0" oki ok);
          let nxt = if fi = nf - 1 then lbl_eq else cont_lbls.(fi + 1) in
          e (Printf.sprintf "br i1 %s, label %%%s, label %%%s" oki nxt lbl_not_eq)
        ) flds
      end;
      lbl lbl_eq;     e "ret i64 1";
      lbl lbl_not_eq; e "ret i64 0";
      Buffer.add_string buf "}\n";
      Buffer.add_buffer ctx.Llvm_ctx.extra_fns buf;
      Some fn_name
    end
  | _ -> None
