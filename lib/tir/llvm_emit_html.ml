(** `~H` sigil codegen: the bodies of [Llvm_emit.emit_expr]'s
    `html_auto_escape` and `html_escape_ctx` arms.

    Phase 2b of specs/plans/2026-08-19-compiler-file-decomposition.md, the
    per-arm delegation Phase 2 deferred.  Every arm keeps its exact position,
    guard and order in [emit_expr]'s match -- match order there is
    load-bearing (non-builtin arms interleave with builtin ones, and the TCO
    arms sit below several builtin arms), so nothing is grouped or reordered.
    Only the arm BODIES live here, byte-identical to the text they replaced.
    [emit_atom] is threaded in as a labelled callback, the convention
    [Llvm_emit_simd] and [Llvm_emit_nmap] established.

    The ordering of the four arms is the whole design of this family: the
    `Safe` fast path must be tried before the general auto-escape arm, and the
    literal-id `html_escape_ctx` arm before the dynamic-id one, because only
    the literal-id arm can make the already-safe-HTML decision statically.
    That ordering is a property of [emit_expr]'s match, which is exactly why
    only bodies moved. *)

open Llvm_ctx

let atom_tir_ty = Llvm_data.atom_tir_ty

(** Normalise [a] (already emitted as [v]) to a real March String for
    escaping.  Uses the constructor-name table when the atom's STATIC type
    names a variant/record the table describes, so an interpolated user ADT
    escapes `Point(1, 2)` rather than `#<tag:0>`; every other shape keeps the
    generic renderer.  Purely a legibility change — the value is escaped
    identically either way, so the security property this file's dispatch
    exists to protect is untouched.

    Both routes render in the REPR convention (nested strings quoted), which
    is what the interpreter's `~H` produces: [march_value_to_string_typed] is
    repr, and the untyped route calls [march_value_to_string_repr] rather
    than [march_value_to_string], which is `to_string`'s SHOW convention
    (the same text for every value except a top-level String, which Show
    leaves bare).  WASM has no ctor
    table and no repr entry ([shape_meta] is off, as in [id_for]), so it keeps
    the plain renderer. *)
let stringify_for_escape ctx (a : Tir.atom) (v : string) : string =
  match Llvm_ctor_desc.id_for ctx (atom_tir_ty a) with
  | Some local_id -> snd (Llvm_ctor_desc.emit_to_string ctx v local_id)
  | None ->
    Llvm_ctor_desc.emit_ensure_if_erased ctx (atom_tir_ty a);
    let s = Llvm_ctx.fresh ctx "vts_str" in
    let fn_name =
      if ctx.shape_meta then "march_value_to_string_repr"
      else "march_value_to_string" in
    Llvm_ctx.emit ctx
      (Printf.sprintf "%s = call ptr @%s(ptr %s)" s fn_name v);
    s

(* Ownership.  Both escaper builtins BORROW their value (Borrow's
   extern_borrow_table): the caller keeps its reference and releases it after
   the call, and each arm below must return a String the caller OWNS.  So an
   arm that hands back a String it did not allocate -- the one inside a
   Safe/Trusted cell -- takes a reference to it, and an arm that allocates an
   intermediate (the to_string of a non-String hole, an IOList flattened for a
   non-HTML context) releases it once the escaper has copied it.  Until
   2026-10-14 the builtins defaulted to owned with nothing freeing the
   argument, so every hole leaked (test/native/h_sigil_hole_leak_probe). *)
let emit_incrc ctx (v : string) =
  emit ctx (Printf.sprintf "call void @march_incrc(ptr %s)" v)

let emit_decrc ctx (v : string) =
  emit ctx (Printf.sprintf "call void @march_decrc(ptr %s)" v)

(** Body of the `html_auto_escape` arm for an [Html.Safe] argument: the
    payload passes through unescaped, which is exactly Safe's contract. *)
let emit_html_auto_escape_safe ~emit_atom ctx (a : Tir.atom)
  : string * string =
  let emit_atom_as ctx ty a =
    let (actual_ty, v) = emit_atom ctx a in coerce ctx actual_ty v ty
  in
    let vp = emit_atom_as ctx "ptr" a in
    let fp = fresh ctx "safe_fp" in
    emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 16" fp vp);
    let r = fresh ctx "safe_s" in
    emit ctx (Printf.sprintf "%s = load ptr, ptr %s" r fp);
    emit_incrc ctx r;
    ("ptr", r)

(** Body of the general `html_auto_escape` arm: decide from the static TIR
    type which values the runtime's polymorphic dispatch can be trusted
    with, and normalise everything else to a real String first. *)
let emit_html_auto_escape ~emit_atom ctx (a : Tir.atom) : string * string =
  let emit_atom_as ctx ty a =
    let (actual_ty, v) = emit_atom ctx a in coerce ctx actual_ty v ty
  in
    let runtime_safe =
      match atom_tir_ty a with
      | Tir.TString | Tir.TInt | Tir.TFloat | Tir.TBool -> true
      | Tir.TCon ("IOList", _) -> true
      (* An unresolved type variable is undecidable STATICALLY, and it is NOT
         hypothetical: a value reaching this hole through a closure stored in
         a container (defunctionalized dispatch, e.g.
         `Bx(Cons(fn x -> ~H"<p>${x}</p>", Nil))`) is not specialised by mono
         and arrives as TVar.  An IOList wants flattening, an ADT must not be
         flattened, and by TAG alone the runtime cannot tell them apart.

         It can by header type id (runtime/march_runtime.h, march_hdr): the
         dyn arm below flattens iff the cell says it is an IOList and
         stringifies-then-escapes everything else, including an unstamped
         cell.  Before the id existed this arm stringified unconditionally,
         which was safe but rendered a genuine IOList partial as `#<tag:2>`
         (pinned as poly_iolist in test/native/h_sigil_adt_interp). *)
      | Tir.TVar _ -> false
      | _ -> false
    in
    let v = emit_atom_as ctx "ptr" a in
    match atom_tir_ty a with
    | Tir.TVar _ when ctx.shape_meta ->
      Llvm_ctor_desc.emit_ensure ctx;
      let r = fresh ctx "haed" in
      emit ctx (Printf.sprintf "%s = call ptr @march_html_auto_escape_dyn(ptr %s)" r v);
      ("ptr", r)
    | _ ->
      let sv = if runtime_safe then v else stringify_for_escape ctx a v in
      let r = fresh ctx "hae" in
      emit ctx (Printf.sprintf "%s = call ptr @march_html_auto_escape(ptr %s)" r sv);
      if not runtime_safe then emit_decrc ctx sv;
      ("ptr", r)

(** Body of the `html_escape_ctx` arm for a COMPILE-TIME escaper id. *)
let emit_html_escape_ctx_static ~emit_atom ctx (id : int) (a : Tir.atom)
  : string * string =
  let emit_atom_as ctx ty a =
    let (actual_ty, v) = emit_atom ctx a in coerce ctx actual_ty v ty
  in
    let is_html_ctx = id = 0 (* Context.escaper_id EscHtml *) in
    (* Html.Safe and IOList are both already-safe HTML, but they are UNWRAPPED
       differently. march_html_auto_escape's C body does not understand Safe at
       all — Task 0 fixed that case in the emitter, by loading field 0 — so
       handing it a Safe returns the empty string. Keep the two apart. *)
    (* Context-indexed trust. Each Trusted* type names the ONE context its
       string may be inserted into verbatim; anywhere else it is escaped like
       any other value. `Safe` is the legacy context-free form and is treated
       as HTML trust.

       This is resolved entirely here, at compile time: the type is static and
       the escaper id was folded by the desugar, so a mismatch costs nothing at
       runtime -- it just takes the escaping path. That is why these are
       separate types rather than one type carrying a context tag; a tag would
       be runtime data and could not be resolved statically.

       All are single-field ADTs, so unwrapping is the same field-0 load the
       Safe path already used.

       Escaper ids are Context.escaper_id / MARCH_ESC_* (see
       runtime/march_ctx_escape.h). A url trust covers the whole-URL, path and
       component escapers, and a css trust both the value and declaration
       ones, because those pairs differ in POSITION within one language, not in
       which language the string is. *)
    let trusted_for name =
      if Collision_set.is_colliding ctx.collision_set name then None
      else
        match name with
        | "Safe" | "TrustedHtml" -> Some [ 0 ]
        | "TrustedAttr" -> Some [ 1 ]
        | "TrustedUrl" -> Some [ 2; 3; 10 ]
        | "TrustedCss" -> Some [ 4; 7 ]
        (* A js trust covers BOTH JS escapers. 5 is a hole inside a string
           literal, 9 a hole at an expression position; they differ in
           POSITION within one language, exactly as the url and css pairs
           above do, and trusting a string as JS trusts it as JS wherever JS
           is being written. This is also what keeps `Html.trust_js` usable at
           all after the 2026-08-20 fix: expression position is the only place
           trusted JS is ever worth inserting, and it is precisely the place
           an untrusted value now gets quoted into inertness. *)
        | "TrustedJs" -> Some [ 5; 9 ]
        | _ -> None
    in
    let trusted_ids =
      match atom_tir_ty a with
      | Tir.TCon (n, _) -> trusted_for n
      | _ -> None
    in
    let is_safe = trusted_ids <> None in
    let is_iolist =
      match atom_tir_ty a with Tir.TCon ("IOList", _) -> true | _ -> false in
    let v = emit_atom_as ctx "ptr" a in
    match atom_tir_ty a with
    | Tir.TVar _ when ctx.shape_meta ->
      (* Erased: undecidable here, decidable at runtime from the cell's header
         type id (runtime/march_runtime.h, march_hdr).  The runtime applies
         exactly this function's static rules -- flatten an IOList and insert
         it verbatim in HTML context, escape everything else -- so the
         security property is enforced by identity rather than by refusing. *)
      Llvm_ctor_desc.emit_ensure ctx;
      let r = fresh ctx "hecdyn" in
      emit ctx
        (Printf.sprintf "%s = call ptr @march_html_escape_ctx_dyn(i64 %d, ptr %s)"
           r id v);
      ("ptr", r)
    | _ ->
    (* Normalise to a real String first, by whichever route actually works for
       this type. `march_value_to_string` CANNOT flatten an IOList — it renders
       the constructor spine as `#<tag:2>` — so a known IOList/Safe must go
       through `march_html_auto_escape`, whose IOList path flattens verbatim.
       Everything else takes to_string (an erased TVar took the dyn arm
       above). *)
    (* [owned]: [v] is an intermediate this arm allocated, not the borrowed
       hole value or the String borrowed out of its Safe/Trusted cell. *)
    let (v, owned) =
      match atom_tir_ty a with
      | Tir.TString -> (v, false)
      | _ when is_safe ->
        (* Boxed single-field ADT: the wrapped String is at offset +16. *)
        let fp = fresh ctx "hec_safe_fp" in
        emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 16" fp v);
        let sv = fresh ctx "hec_safe_s" in
        emit ctx (Printf.sprintf "%s = load ptr, ptr %s" sv fp);
        (sv, false)
      | _ when is_iolist ->
        let fv = fresh ctx "hec_flat" in
        emit ctx
          (Printf.sprintf "%s = call ptr @march_html_auto_escape(ptr %s)" fv v);
        (fv, true)
      | _ ->
        (stringify_for_escape ctx a v, true)
    in
    let trust_covers_this_context =
      match trusted_ids with
      | Some ids -> List.mem id ids
      | None -> is_html_ctx && is_iolist
    in
    if trust_covers_this_context then begin
      (* The value is trusted for exactly this context: insert verbatim. *)
      if not owned then emit_incrc ctx v;
      ("ptr", v)
    end else begin
      let r = fresh ctx "hec" in
      emit ctx
        (Printf.sprintf
           "%s = call ptr @march_html_escape_ctx(i64 %d, ptr %s)" r id v);
      if owned then emit_decrc ctx v;
      ("ptr", r)
    end

(** Body of the `html_escape_ctx` arm for a RUNTIME escaper id. *)
let emit_html_escape_ctx_dynamic ~emit_atom ctx (idx : Tir.atom)
  (a : Tir.atom) : string * string =
  let emit_atom_as ctx ty a =
    let (actual_ty, v) = emit_atom ctx a in coerce ctx actual_ty v ty
  in
    let id_v = emit_atom_as ctx "i64" idx in
    let v = emit_atom_as ctx "ptr" a in
    match atom_tir_ty a with
    | Tir.TVar _ when ctx.shape_meta ->
      (* Same dyn arm as the static-id path: decided by header type id. *)
      Llvm_ctor_desc.emit_ensure ctx;
      let r = fresh ctx "hecdyn" in
      emit ctx
        (Printf.sprintf "%s = call ptr @march_html_escape_ctx_dyn(i64 %s, ptr %s)"
           r id_v v);
      ("ptr", r)
    | _ ->
    let (v, owned) =
      match atom_tir_ty a with
      | Tir.TString -> (v, false)
      | _ ->
        (stringify_for_escape ctx a v, true)
    in
    let r = fresh ctx "hecd" in
    emit ctx
      (Printf.sprintf "%s = call ptr @march_html_escape_ctx(i64 %s, ptr %s)"
         r id_v v);
    if owned then emit_decrc ctx v;
    ("ptr", r)


(** Body of the `html_hole` arm for a COMPILE-TIME escaper id: the hole form
    the ~H desugar emits, which returns an IOList rather than a String.

    A nested IOList partial in HTML context is already-safe markup, and
    [emit_html_escape_ctx_static] would flatten it into a fresh String only
    for the template to wrap that String back up as a leaf: a full copy of
    the partial per enclosing template, so a layout copied the whole page.
    Here it is handed back as the hole's IOList instead.  The argument is
    borrowed (Borrow's extern_borrow_table), so the shared cell gets a
    reference of its own.  Every other value takes exactly the String path
    [emit_html_escape_ctx_static] takes and is wrapped as one leaf, so the
    escaping and trust decisions stay in one place. *)
let emit_html_hole_static ~emit_atom ctx (id : int) (a : Tir.atom)
  : string * string =
  match atom_tir_ty a with
  | Tir.TCon ("IOList", _) when id = 0 (* Context.escaper_id EscHtml *) ->
    let (actual_ty, v) = emit_atom ctx a in
    let v = coerce ctx actual_ty v "ptr" in
    emit_incrc ctx v;
    ("ptr", v)
  | Tir.TVar _ when ctx.shape_meta ->
    let (actual_ty, v) = emit_atom ctx a in
    let v = coerce ctx actual_ty v "ptr" in
    Llvm_ctor_desc.emit_ensure ctx;
    let r = fresh ctx "holedyn" in
    emit ctx
      (Printf.sprintf "%s = call ptr @march_html_hole_dyn(i64 %d, ptr %s)" r id v);
    ("ptr", r)
  | _ ->
    let (_, s) = emit_html_escape_ctx_static ~emit_atom ctx id a in
    let r = fresh ctx "hole" in
    emit ctx (Printf.sprintf "%s = call ptr @march_iolist_leaf(ptr %s)" r s);
    ("ptr", r)

(** Body of the `html_hole` arm for a RUNTIME escaper id.  The desugar always
    emits a literal id; this keeps a hand-written call correct: the String
    path of [emit_html_escape_ctx_dynamic], wrapped as one leaf. *)
let emit_html_hole_dynamic ~emit_atom ctx (idx : Tir.atom) (a : Tir.atom)
  : string * string =
  let (_, s) = emit_html_escape_ctx_dynamic ~emit_atom ctx idx a in
  let r = fresh ctx "holed" in
  emit ctx (Printf.sprintf "%s = call ptr @march_iolist_leaf(ptr %s)" r s);
  ("ptr", r)

(** Body of the `html_render` arm: a whole `~H` template in one runtime call
    (march_html_render), the native lowering of [IOList.html_template] in
    [Lower_expr].  The arguments come in (code, value) pairs: code -1 is a
    literal chunk, -2 an injected fragment (island SSR, CSRF token), and a
    code >= 0 a hole with that escaper id.

    Each part is passed raw when the runtime can finish it without help -- a
    literal, a String to escape, an Int in a context where digits need no
    escaping, a nested IOList in HTML context (linked in, as
    [emit_html_hole_static] does), an erased value (decided at run time, as
    march_html_hole_dyn decides).  Everything else goes through
    [emit_html_escape_ctx_static] exactly as a lone hole would, so the trust
    and escaping decisions stay in one place, and the escaped String it
    returns is released after the call.  Every value is borrowed
    (Borrow.all_args_borrowed_builtins). *)
let emit_html_render ?hb ~emit_atom ctx (args : Tir.atom list) : string * string =
  let hr_lit = 1 lsl 16 and hr_iolist = 2 lsl 16 and hr_int = 3 lsl 16
  and hr_str = 4 lsl 16 and hr_verb = 5 lsl 16 and hr_dyn = 6 lsl 16 in
  let rec pairs = function
    | Tir.ALit (March_ast.Ast.LitInt code) :: v :: rest -> (code, v) :: pairs rest
    | [] -> []
    | _ -> failwith "LLVM emit: html_render expects (code, value) pairs"
  in
  let ps = pairs args in
  let n = List.length ps in
  let ks = fresh ctx "hrk" and vs = fresh ctx "hrv" in
  emit ctx (Printf.sprintf "%s = alloca [%d x i64]" ks n);
  emit ctx (Printf.sprintf "%s = alloca [%d x ptr]" vs n);
  let owned = ref [] in
  List.iteri (fun i (code, a) ->
    let as_ptr () = let (t, v) = emit_atom ctx a in coerce ctx t v "ptr" in
    let kind, v =
      match a with
      | Tir.ALit (March_ast.Ast.LitString lit) when code = -1 && hb <> None ->
        (* hb_render takes a literal as its bytes and length (HR_RAW):
           no string object to fetch for it *)
        ((7 lsl 16) lor (String.length lit lsl 24), Llvm_ctx.intern_string ctx lit)
      | _ ->
      if code = -1 then (hr_lit, as_ptr ())
      else if code = -2 then
        (match atom_tir_ty a with
         | Tir.TCon ("IOList", _) -> (hr_iolist, as_ptr ())
         | _ -> (hr_verb, as_ptr ()))
      else
        match atom_tir_ty a with
        | Tir.TCon ("IOList", _) when code = 0 -> (hr_iolist, as_ptr ())
        | Tir.TVar _ when ctx.shape_meta ->
          let p = as_ptr () in
          Llvm_ctor_desc.emit_ensure ctx;
          (hr_dyn lor code, p)
        | Tir.TString -> (hr_str lor code, as_ptr ())
        | Tir.TInt when code = 0 || code = 1 || code = 6 ->
          let (t, v) = emit_atom ctx a in
          let iv = coerce ctx t v "i64" in
          let p = fresh ctx "hrint" in
          emit ctx (Printf.sprintf "%s = inttoptr i64 %s to ptr" p iv);
          (hr_int lor code, p)
        | _ ->
          let (_, s) = emit_html_escape_ctx_static ~emit_atom ctx code a in
          owned := s :: !owned;
          (hr_verb, s)
    in
    let kslot = fresh ctx "hrks" and vslot = fresh ctx "hrvs" in
    emit ctx (Printf.sprintf "%s = getelementptr [%d x i64], ptr %s, i64 0, i64 %d" kslot n ks i);
    emit ctx (Printf.sprintf "store i64 %d, ptr %s" kind kslot);
    emit ctx (Printf.sprintf "%s = getelementptr [%d x ptr], ptr %s, i64 0, i64 %d" vslot n vs i);
    emit ctx (Printf.sprintf "store ptr %s, ptr %s" v vslot)) ps;
  match hb with
  | None ->
    let r = fresh ctx "hr" in
    emit ctx (Printf.sprintf "%s = call ptr @march_html_render(i64 %d, ptr %s, ptr %s)" r n ks vs);
    List.iter (fun s -> emit_decrc ctx s) !owned;
    ("ptr", r)
  | Some h ->
    (* hb_render (Html_dps): append the same parts to the render buffer [h]
       (an Int handle) instead of returning an IOList.  Value: Unit. *)
    let (t, hv) = emit_atom ctx h in
    let hi = coerce ctx t hv "i64" in
    emit ctx (Printf.sprintf "call void @march_hb_render(i64 %s, i64 %d, ptr %s, ptr %s)" hi n ks vs);
    List.iter (fun s -> emit_decrc ctx s) !owned;
    ("i64", "0")
