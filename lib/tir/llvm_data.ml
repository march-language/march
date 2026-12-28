(** LLVM emission: data-representation helpers for the aggregate emit arms
    (EAlloc / EStackAlloc / EReuse / ETuple / ERecord / EField / EUpdate) —
    GEP-offset load/store primitives, heap/stack allocation, constructor
    lookup, generic-field-type resolution, and record-shape metadata.

    Wave 3 Task 5 (chunk 2) split: moved verbatim out of [llvm_emit.ml] —
    same discipline as the Wave 3 Task 3 [Llvm_ctx] split: whole-definition
    moves, no behavior change, fully-qualified references (no [open]).  The
    EAlloc/EStackAlloc/EReuse/ETuple/ERecord/EField/EUpdate match arms
    themselves stay in [llvm_emit.ml]'s [emit_expr] (they are cases of a
    match, not standalone functions — there is no seam to lift them across
    without duplicating the [Tir.expr] pattern match itself); they call the
    helpers below by their qualified names.  [emit_case] (now in [Llvm_case])
    also calls into this module for constructor/field lookups. *)

(* ── GEP helpers ─────────────────────────────────────────────────────── *)

let emit_load_tag ctx obj_val =
  let tp = Llvm_ctx.fresh ctx "tgp" in
  let tv = Llvm_ctx.fresh ctx "tag" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 8"  tp obj_val);
  Llvm_ctx.emit ctx (Printf.sprintf "%s = load i32, ptr %s, align 4" tv tp);
  tv

(* Header stores.  [type_id] is the boxed-ADT type id for the pad word
   ([Llvm_ctx.ctor_entry.ce_type_id], built by [Llvm_toplevel.build_ctor_info]
   from [Llvm_ctx.type_id_of_name]; 0 = none, for a record / tuple / closure
   cell, which keeps the pad word's positive meanings).  [emit_store_tag] is the RESTAMP used
   by every FBIP reuse / alloc-hole / stack-cell path, so it always writes the
   pad word too: a reused cell may have belonged to a different type (reuse
   is matched by arity, not by name), and leaving its old id behind would
   have the runtime render the new value as the old type.  Two adjacent i32
   stores rather than one packed i64 so the emitter stays endian-agnostic;
   LLVM merges them. *)
let emit_store_tag ctx obj_val tag_int type_id =
  let tp = Llvm_ctx.fresh ctx "tgp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 8" tp obj_val);
  Llvm_ctx.emit ctx (Printf.sprintf "store i32 %d, ptr %s, align 4" tag_int tp);
  let ip = Llvm_ctx.fresh ctx "tidp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 12" ip obj_val);
  Llvm_ctx.emit ctx (Printf.sprintf "store i32 %d, ptr %s, align 4" type_id ip)

(** Write ONLY the tag, leaving the pad word untouched.  For a cell that is
    reused as its OWN type and carries something else in pad that is still
    valid -- today exactly one caller: the actor-struct state write-back,
    whose cell keeps the record shape id [emit_set_shape] stamped at
    allocation and which `get_actor_field`/`set_actor_field` look a field up
    by name through.  Do NOT reach for this on a cross-type reuse: there the
    pad word describes the OLD type and must be rewritten. *)
let emit_store_tag_keep_pad ctx obj_val tag_int =
  let tp = Llvm_ctx.fresh ctx "tgp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 8" tp obj_val);
  Llvm_ctx.emit ctx (Printf.sprintf "store i32 %d, ptr %s, align 4" tag_int tp)

(* A heap-cell slot is 8 bytes wide ([Llvm_ctx.alloc_size]).  An unboxed
   aggregate's struct type is wider, so storing or loading one at a slot would
   run over the neighbouring fields.  Fail loudly rather than corrupt: the
   caller wanted [Llvm_ctx.llvm_field_ty], which boxes. *)
let check_slot_ty (ctx : Llvm_ctx.ctx) (where : string) (ty_str : string) =
  match Kind.unboxed_of_llvm_ty ctx.Llvm_ctx.k_table ty_str with
  | None -> ()
  | Some (tname, _, _) ->
    failwith (Printf.sprintf
      "LLVM emit: %s with slot type %s (unboxed aggregate `%s`) — a heap slot \
       is 8 bytes; use Llvm_ctx.llvm_field_ty ctx so the value is boxed"
      where ty_str tname)

let emit_store_field ctx obj_val i ty_str val_str =
  if ty_str = "ptr" then Llvm_ctx.disown_closure_value ctx val_str;
  check_slot_ty ctx "emit_store_field" ty_str;
  let offset = 16 + i * 8 in
  let fp = Llvm_ctx.fresh ctx "fp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 %d" fp obj_val offset);
  Llvm_ctx.emit ctx (Printf.sprintf "store %s %s, ptr %s, align 8" ty_str val_str fp)

let emit_load_field ctx obj_val i ty_str =
  check_slot_ty ctx "emit_load_field" ty_str;
  let offset = 16 + i * 8 in
  let fp = Llvm_ctx.fresh ctx "fp" in
  let fv = Llvm_ctx.fresh ctx "fv" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 %d" fp obj_val offset);
  Llvm_ctx.emit ctx (Printf.sprintf "%s = load %s, ptr %s, align 8" fv ty_str fp);
  fv

(* ── Alloc helpers ───────────────────────────────────────────────────── *)

(* march_alloc writes the whole 16-byte header itself (rc=1, tag=0, pad=0;
   the PAYLOAD is not zeroed -- it is a plain malloc), so the pad word is
   already 0 here and only a nonzero type id needs a store.  Every field
   slot must then be stored by the caller of this helper. *)
let emit_heap_alloc ctx tag_int n_fields type_id =
  let ptr = Llvm_ctx.fresh ctx "hp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = call ptr @march_alloc(i64 %d)" ptr (Llvm_ctx.alloc_size n_fields));
  let tp = Llvm_ctx.fresh ctx "tgp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 8" tp ptr);
  Llvm_ctx.emit ctx (Printf.sprintf "store i32 %d, ptr %s, align 4" tag_int tp);
  if type_id <> 0 then begin
    let ip = Llvm_ctx.fresh ctx "tidp" in
    Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 12" ip ptr);
    Llvm_ctx.emit ctx (Printf.sprintf "store i32 %d, ptr %s, align 4" type_id ip)
  end;
  ptr

let emit_stack_alloc ctx n_fields =
  let ptr = Llvm_ctx.fresh ctx "sp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = alloca [%d x i8], align 8" ptr (Llvm_ctx.alloc_size n_fields));
  (* zero the header *)
  Llvm_ctx.emit ctx (Printf.sprintf "store i64 0, ptr %s, align 8" ptr);
  (* zero the tag+pad word too: alloca memory is garbage, and the pad word
     (offset 12) is read as the record shape id by the native runtime *)
  let hw = Llvm_ctx.fresh ctx "tgp" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = getelementptr i8, ptr %s, i64 8" hw ptr);
  Llvm_ctx.emit ctx (Printf.sprintf "store i64 0, ptr %s, align 8" hw);
  ptr

(* ── Constructor lookup ──────────────────────────────────────────────── *)

let ctor_entry ctx name n_args_fallback =
  match Hashtbl.find_opt ctx.Llvm_ctx.ctor_info name with
  | Some e -> e
  | None   ->
    (* Exact key not found: try to find a type-qualified key ending in ".<name>".
       This handles pattern matches on constructors whose scrutinee type is TVar "_"
       (unknown at codegen time), e.g. nested match arms where the inner value's
       type was not propagated through the pattern-matrix compiler, and a
       module's own type keyed bare ("HEntry.HLeaf") while [ctor_info] holds it
       module-qualified ("HashMap.HEntry.HLeaf").

       Several entries can end in ".<name>".  The candidates are SORTED by key,
       so the pick never depends on [Hashtbl] iteration order (which moves with
       the number of types in the module: the same source used to resolve
       "HEntry.HLeaf" to Hamt's, HashMap's or Map's entry depending on what
       else the program declared).  Among them the call-site arity breaks the
       tie (Heap.HLeaf with 0 fields against HEntry.HLeaf with 3).

       Same arity AND the same fields (the three HEntry declarations,
       File.Seq/Seq.Seq): any candidate lays the cell out correctly, and one
       key always gets one answer, so construction and matching agree.

       Same arity but DIFFERENT fields cannot be resolved here: whichever is
       picked, the other type's fields would be stored and loaded at the wrong
       types.  Lowering keys those by declaring module
       ([Lower_state.ctor_shape_conflict_tbl]) so they do not reach this
       point.  What still does is a use that carries no type at all (a
       harness lowering without a type map, a bare constructor outside every
       declaring module); for it the sorted pick is at least the same on
       every build. *)
    let suffix = "." ^ name in
    let suffix_len = String.length suffix in
    let candidates = Hashtbl.fold (fun k v acc ->
        let klen = String.length k in
        if klen > suffix_len &&
           String.equal (String.sub k (klen - suffix_len) suffix_len) suffix
        then (k, v) :: acc
        else acc
      ) ctx.Llvm_ctx.ctor_info [] in
    let candidates = List.sort (fun (a, _) (b, _) -> String.compare a b) candidates in
    let found = match candidates with
      | [] -> None
      | [(_, single)] -> Some single
      | many ->
        let same_arity = List.filter (fun (_, e) ->
            List.length e.Llvm_ctx.ce_fields = n_args_fallback) many in
        (match same_arity with
         | [] -> Some (snd (List.hd many))
         | (_, first) :: _ -> Some first)
    in
    (match found with
     | Some e -> e
     | None ->
       { Llvm_ctx.ce_tag = 0; ce_fields = List.init n_args_fallback (fun _ -> Tir.TVar "_");
         ce_type_id = 0 })

(** Return concrete field types for [ctor_name] given the scrutinee's TIR type.
    When the scrutinee is a concrete [TCon(name, ty_args)] (e.g. List(Int)),
    substitutes type variable parameters with the concrete arguments so that
    scalar fields (Int, Bool, …) get their real LLVM type instead of "ptr".
    Falls back to [ctor_entry] (which may contain TVar placeholders) otherwise. *)
let resolve_ctor_fields ctx scrut_tir_ty ctor_name n_args =
  match scrut_tir_ty with
  | Tir.TTuple ts -> ts   (* tuple patterns ($TupleN): the element types ARE the field types *)
  | Tir.TCon (type_name, ty_args) ->
    (* poly_ctors is keyed by the BARE ctor name, but a nested pattern's
       sub-case carries the qualified tag ("Option.Some").  Looking that up
       verbatim missed, fell back to the declared ['a] fields, and an
       erased-slot Float box inside [Some(Some(f))] was then bound as a heap
       pointer nobody released: one leaked box per match. *)
    let generic =
      match Hashtbl.find_opt ctx.Llvm_ctx.poly_ctors (type_name, ctor_name) with
      | Some _ as hit -> hit
      | None ->
        (match String.rindex_opt ctor_name '.' with
         | Some i ->
           Hashtbl.find_opt ctx.Llvm_ctx.poly_ctors
             (type_name, String.sub ctor_name (i + 1) (String.length ctor_name - i - 1))
         | None -> None)
    in
    let bare_ctor = match String.rindex_opt ctor_name '.' with
      | Some i -> String.sub ctor_name (i + 1) (String.length ctor_name - i - 1)
      | None -> ctor_name in
    let instantiate param_names generic_fields =
      if List.length param_names = List.length ty_args then
        Some (List.map (Llvm_eq.apply_ty_subst (List.combine param_names ty_args))
                generic_fields)
      else None in
    (match Hashtbl.find_opt ctx.Llvm_ctx.type_params type_name, generic with
     | Some param_names, Some generic_fields
       when List.length param_names = List.length ty_args ->
       let subst = List.combine param_names ty_args in
       List.map (Llvm_eq.apply_ty_subst subst) generic_fields
     | None, None ->
       (* A short name several modules declare ([HEntry] in Map, HashMap and
          Hamt) is registered only under its qualified spellings, so the bare
          [TCon] a module's own code matches on finds neither table entry and
          fell back to the declared fields: a [Map(Float, v)] leaf's Float key
          box was then bound as an ordinary heap field and leaked on every
          destructure.  Use the qualified candidates when they all instantiate
          to the same fields; any disagreement keeps the fallback. *)
       let suffix = "." ^ type_name in
       let cands = Hashtbl.fold (fun q param_names acc ->
           if String.ends_with ~suffix q then
             match Hashtbl.find_opt ctx.Llvm_ctx.poly_ctors (q, bare_ctor) with
             | Some gf -> instantiate param_names gf :: acc
             | None -> acc
           else acc) ctx.Llvm_ctx.type_params [] in
       (match cands with
        | Some first :: rest
          when List.length first = n_args
               && List.for_all (fun c -> c = Some first) rest -> first
        | _ -> (ctor_entry ctx ctor_name n_args).Llvm_ctx.ce_fields)
     | _ ->
       (ctor_entry ctx ctor_name n_args).Llvm_ctx.ce_fields)
  | _ ->
    (ctor_entry ctx ctor_name n_args).Llvm_ctx.ce_fields

(** Look up the sorted field list for a record type.
    For TCon types, tries the name as-is then progressively strips leading
    module-path segments ("Conduit.Config" → "Config") so that qualified type
    names produced by the typechecker resolve against the bare-named entries
    stored in field_map by the lowering pass.
    Fields are returned in alphabetical order to match the record construction
    order used by lower.ml (which sorts fields at allocation sites). *)
let get_record_fields ctx (ty : Tir.ty) : (string * Tir.ty) list =
  match ty with
  | Tir.TRecord fields -> fields   (* already sorted alphabetically at construction *)
  | Tir.TCon (name, _) ->
    (* Field definitions are stored under the qualified type name (e.g.
       "Conduit.Config").  Fall back to progressively stripping module
       prefixes for any types that were registered under a bare name. *)
    let rec find n =
      match Hashtbl.find_opt ctx.Llvm_ctx.field_map n with
      | Some fields ->
        (* Sort alphabetically to match the construction order used in lower.ml *)
        List.sort (fun (a, _) (b, _) -> String.compare a b) fields
      | None ->
        (match String.index_opt n '.' with
         | None -> []
         | Some i -> find (String.sub n (i + 1) (String.length n - i - 1)))
    in
    find name
  | _ -> []

(** Find the index and type of [field_name] in the record described by [ty]. *)
let field_index_for ctx (ty : Tir.ty) (field_name : string) : int * Tir.ty =
  let fields = get_record_fields ctx ty in
  let rec find i = function
    | [] -> (0, Tir.TVar "_")   (* fallback: field not found *)
    | (n, ft) :: _ when n = field_name -> (i, ft)
    | _ :: rest -> find (i + 1) rest
  in
  find 0 fields

(* ── Record shape metadata (native record introspection) ─────────────── *)

(** Static TIR type of an atom (used for shape kinds and builtin kind hints). *)
let atom_tir_ty : Tir.atom -> Tir.ty = Tir_names.atom_ty

(** Field kind char for the runtime shape descriptor — describes the natural
    in-slot representation (must match runtime/march_records.h):
    'i' raw i64 scalar, 'f' raw double bits, 'p' heap pointer, 'g' unknown. *)
let shape_kind_char : Tir.ty -> char = function
  | Tir.TInt | Tir.TBool | Tir.TUnit -> 'i'
  | Tir.TFloat -> 'f'
  | Tir.TVar _ -> 'g'
  | _ -> 'p'

(** Canonical shape descriptor "name:k;name:k;..." with fields sorted by name
    — the same order record slots are laid out in. *)
let shape_desc (fields : (string * Tir.ty) list) : string =
  let sorted = List.sort (fun (a, _) (b, _) -> String.compare a b) fields in
  String.concat "" (List.map (fun (n, t) ->
    Printf.sprintf "%s:%c;" n (shape_kind_char t)) sorted)

(** Separates a descriptor's fields from the deep-drop function name a
    record type with heap fields carries ([shape_desc_with_drop]).  The
    runtime's descriptor parser reads only the [nfields] "name:k;" entries
    and ignores what follows the last [;]. *)
let shape_drop_sep = '#'

(** [shape_desc fields], plus [#<drop fn>] when the module defines the
    record's deep-drop function ([Tir_names.record_drop_fn_name]).  The suffix
    makes the shape id distinct per field TYPES, not just per field kinds
    (two records with one String field and one List field share "name:p;"),
    so the runtime can map a shape id to the one drop that fits it
    ([march_record_register_drops], [march_decrc_erased]): a record released
    through an erased type is then released deeply
    (specs/progress/2026-10-12-erased-record-shallow-release.md). *)
let shape_desc_with_drop ctx (fields : (string * Tir.ty) list) : string =
  let base = shape_desc fields in
  let drop = Tir_names.record_drop_fn_name fields in
  if Hashtbl.mem ctx.Llvm_ctx.top_fns drop
  then Printf.sprintf "%s%c%s" base shape_drop_sep drop
  else base

(** The (descriptor global, id-cache global, drop function) of every record
    shape this module stamped with a drop suffix, sorted. *)
let shape_drop_registrations ctx : (string * string * string) list =
  Hashtbl.fold (fun desc (dg, cg) acc ->
      match String.index_opt desc shape_drop_sep with
      | Some i ->
        (dg, cg, String.sub desc (i + 1) (String.length desc - i - 1)) :: acc
      | None -> acc)
    ctx.Llvm_ctx.rec_shape_globals []
  |> List.sort compare

(** Emit (once per shape) the descriptor string constant and the i32 id-cache
    global; returns (desc_global, cache_global). *)
let ensure_shape_globals ctx (desc : string) : string * string =
  match Hashtbl.find_opt ctx.Llvm_ctx.rec_shape_globals desc with
  | Some pair -> pair
  | None ->
    let dg = Llvm_ctx.intern_string ctx desc in
    ctx.Llvm_ctx.str_ctr <- ctx.Llvm_ctx.str_ctr + 1;
    let cg = Printf.sprintf "@.recshape%d" ctx.Llvm_ctx.str_ctr in
    Buffer.add_string ctx.Llvm_ctx.preamble
      (Printf.sprintf "%s = internal global i32 0\n" cg);
    Hashtbl.replace ctx.Llvm_ctx.rec_shape_globals desc (dg, cg);
    (dg, cg)

(** Stamp the interned shape id of [fields] into record cell [ptr]'s header
    pad word.  No-op on WASM targets (no native runtime registry). *)
let emit_set_shape ctx ptr (fields : (string * Tir.ty) list) =
  if ctx.Llvm_ctx.shape_meta then begin
    let (dg, cg) = ensure_shape_globals ctx (shape_desc_with_drop ctx fields) in
    Llvm_ctx.emit ctx (Printf.sprintf
      "call void @march_record_set_shape(ptr %s, ptr %s, ptr %s)" ptr dg cg)
  end
