(** P10 Phase 2/2c — inline NativeArray.map closures.

    Runs once, after Opt (bin/main.ml) — needs Inline to have already
    flattened the [NativeArray.map_int]/[map_float] stdlib wrapper into its
    call site; at Defun time the closure allocation and the
    native_int_arr_map/native_float_arr_map call are still in two different
    function bodies. Handles two shapes, both keyed off the same
    eligibility bar: the closure is a fresh lambda used exactly once,
    precisely as the map call's 2nd argument.

    Phase 2 — non-capturing (EAlloc's arg list is the singleton
    [apply_fn_ptr], no captured free vars):

      let $clo = EAlloc(closure_ty, [apply_fn_ptr]) in
      ... EApp(native_int_arr_map/native_float_arr_map, [arr; AVar $clo]) ...

    Since the closure holds nothing, it's dropped outright and the call is
    rewritten to reference the apply fn directly, with llvm_emit.ml passing
    `null` for $clo (the apply body never reads it):

      EApp(__native_int_arr_map_inline/__native_float_arr_map_inline,
           [arr; AVar apply_fn])

    Phase 2c — capturing (EAlloc's arg list has one or more captured free
    vars after the fn ptr): the closure struct is a real, live value the
    apply body actually reads from, so nothing upstream is touched — no
    allocation dropped, no alias-copy lets or Perceus RC ops disturbed.
    Only the terminal call is rewritten in place, to a 3-arg form that
    keeps the closure pointer as a genuine 3rd argument instead of null:

      EApp(__native_int_arr_map_inline/__native_float_arr_map_inline,
           [arr; AVar apply_fn; AVar clo])

    Either way, llvm_emit.ml recognizes the synthetic names and emits a
    loop that calls the apply fn directly (same LLVM module -> inlinable),
    instead of going through the C runtime's opaque closure-pointer
    indirection (a different translation unit -> never inlinable, so never
    vectorizable). See specs/optimizations.md P10 for the vectorization
    story in each case (Phase 2 only benefits Int in practice — Float's
    per-element box/unbox call still blocks the vectorizer; Phase 2c's
    captured-var load is loop-invariant and typically gets hoisted once
    inlined, so the loop body is no worse off than Phase 2's).

    This is a narrow, conservative peephole either way: any shape it
    doesn't recognize (a closure stored in a variable and reused, one whose
    alias chain never resolves to a bare map call, ...) is left completely
    untouched and falls back to the existing, correct,
    closure-struct-and-indirect-call path. *)

let target_map_names =
  [ "native_int_arr_map"; "native_float_arr_map";
    "native_f32_arr_map"; "native_i32_arr_map"; "native_u8_arr_map" ]

(* P10 Phase 2/2c's two-array counterpart (map2 added 2026-07-27 to unblock
   DataFrame.col_add_col). Same eligibility bar and inlining trick as the
   single-array case above -- a fresh, single-use closure whose apply fn is
   called directly instead of through the runtime's closure-pointer
   indirection -- just with 2 leading NativeArray args instead of 1 before
   the trailing closure arg, and a 2-param ($clo, a, b) apply fn instead of
   1-param. See [find_target_call2]/[subst_call2]/[find_target_call_var2]/
   [subst_call_capturing2] below and [Llvm_emit.emit_native_map2_inline_loop]. *)
let target_map2_names =
  [ "native_int_arr_map2"; "native_float_arr_map2";
    "native_f32_arr_map2"; "native_i32_arr_map2"; "native_u8_arr_map2" ]

(* Fold counterpart (2026-09-30, specs/plans/2026-09-30-nativearray-fold-inline-loop.md).
   The builtin's argument order is (acc, arr, f) -- the stdlib wrapper
   [fold_int(arr, acc, f)] swaps the first two -- so the closure is the LAST of
   three arguments, exactly the map2 call shape, and the callback is binary
   ([$clo], acc, elem), exactly the map2 callback shape. That is why the map2
   substitution functions ([subst_call2], [subst_call_capturing2]) serve fold
   unchanged: they match on the target name and the trailing closure atom only.

   Unlike map/map2, fold is only inlined when the accumulator is a SCALAR of the
   element's own boundary type (see [fold_callback_kind]): the runtime fold's
   accumulator RC rule ([fold_release_prev_acc], runtime/march_runtime.c) is only
   trivially satisfied when the accumulator is never a heap value. Every other
   fold keeps the runtime path. *)
let target_fold_names =
  [ "native_int_arr_fold"; "native_float_arr_fold";
    "native_f32_arr_fold"; "native_i32_arr_fold"; "native_u8_arr_fold" ]

(* Narrow-widths task (2026-08): generalized from the old fixed if/else so
   f32/i32/u8 don't need their own arms -- the inline symbol is always
   derived from the builtin name by stripping the "_map"/"_map2" suffix and
   re-wrapping it, e.g. "native_f32_arr_map" -> "__native_f32_arr_map_inline"
   (~unboxed:true -> "..._inline_unboxed"). Produces the EXACT SAME strings
   as the old hard-coded table for the two legacy widths -- verified by the
   IR-identical regression bar in test/dune's native_arr_map_inline_unboxed
   grep counts. *)
let inline_name_of ~unboxed (name : string) : string =
  let has_suffix suf s =
    let ls = String.length suf and ln = String.length s in
    ln >= ls && String.sub s (ln - ls) ls = suf
  in
  let strip_suffix suf s = String.sub s 0 (String.length s - String.length suf) in
  let unboxed_sfx = if unboxed then "_unboxed" else "" in
  if has_suffix "_map2" name then
    "__" ^ strip_suffix "_map2" name ^ "_map2_inline" ^ unboxed_sfx
  else if has_suffix "_fold" name then
    "__" ^ strip_suffix "_fold" name ^ "_fold_inline" ^ unboxed_sfx
  else if has_suffix "_map" name then
    "__" ^ strip_suffix "_map" name ^ "_map_inline" ^ unboxed_sfx
  else name

(** Float-boxing Stage 4, Option B — the unboxed variant of an apply fn.

    [Tir_names.is_apply_fn] (the single predicate every box/unbox decision
    in [lib/tir/llvm_toplevel.ml]'s function-emission code keys off) is a
    pure name check: does the name contain the literal substring
    ["$apply$"]. It is not a structural/TIR-level marker — the lifted
    lambda's [fn_def] already carries its natural, concrete parameter and
    return types; boxing is purely a codegen-time decision applied because
    the name matches. So emitting the EXACT SAME [fn_def] under a
    differently-shaped name — one that does not contain ["$apply$"] — makes
    the existing, unmodified emission code treat it as an ordinary
    function: natural `double`/`i64` params and return, no
    march_alloc_float/march_unbox_float anywhere. This produces a second,
    unboxed entry point for the same lambda body with zero changes to
    [llvm_toplevel.ml].

    [apply_name] is always ["<fn>$apply$<uid>"] ([Tir_names.apply_fn_name]);
    splice out the "$apply$" marker itself (not just append past it — a
    name like "foo$apply$3U" would still CONTAIN "$apply$" as a substring
    and get boxed anyway). *)
let unboxed_name_of (apply_name : string) : string =
  let marker = "$apply$" in
  let mlen = String.length marker and nlen = String.length apply_name in
  let rec find i =
    if i + mlen > nlen then None
    else if String.sub apply_name i mlen = marker then Some i
    else find (i + 1)
  in
  match find 0 with
  | Some i ->
    String.sub apply_name 0 i ^ "$mapfast$" ^
    String.sub apply_name (i + mlen) (nlen - i - mlen)
  | None -> apply_name ^ "$mapfast$0"

(** True iff [fn]'s callback signature (every param after $clo, and the
    return type) is concretely Float — i.e. eligible for the unboxed
    variant. A [TVar] (unresolved generic) or any non-Float param/return
    means the boxed ptr ABI is still needed (either it's not Float at all,
    or its concrete type isn't known here). *)
let is_all_float_signature (fn : Tir.fn_def) : bool =
  fn.Tir.fn_ret_ty = Tir.TFloat
  && (match fn.Tir.fn_params with
      | _clo :: rest -> List.for_all (fun (p : Tir.var) -> p.Tir.v_ty = Tir.TFloat) rest
      | [] -> false)

(** If [target_name] is one of the float-boundary map builtins
    (["native_float_arr_map"]/["native_float_arr_map2"] or, since the
    narrow-widths task, ["native_f32_arr_map"]/["native_f32_arr_map2"] --
    both have concrete `Float`-only March signatures) and the apply fn
    behind [apply_var] has an all-Float signature, synthesize its unboxed
    clone (pushing it onto [extra_fns] so [run] can add it to the module) and
    return a fresh [Tir.var] referencing it — same construction
    [Defun.lift_lambda] uses for the boxed fn-pointer atom (opaque
    [TPtr TUnit], never RC'd: a code address, not a heap value). Returns
    [None] for anything else (Int/i32/u8 have no box to skip -- their wire
    values are tagged immediates, not heap floats -- and a non-Float or
    still-generic signature keeps the boxed path). *)
let try_unboxed_variant (apply_fns : (string, Tir.fn_def) Hashtbl.t)
    (extra_fns : Tir.fn_def list ref) (target_name : string) (apply_var : Tir.var)
    : Tir.var option =
  if target_name <> "native_float_arr_map" && target_name <> "native_float_arr_map2"
  && target_name <> "native_f32_arr_map" && target_name <> "native_f32_arr_map2"
  && target_name <> "native_float_arr_fold" && target_name <> "native_f32_arr_fold" then None
  else
    match Hashtbl.find_opt apply_fns apply_var.Tir.v_name with
    | Some fn when is_all_float_signature fn ->
      let unboxed_name = unboxed_name_of fn.Tir.fn_name in
      if not (List.exists (fun f -> f.Tir.fn_name = unboxed_name) !extra_fns) then begin
        Provenance.record unboxed_name ~from:fn.Tir.fn_name
          ~derived:(Provenance.Clone_of (fn.Tir.fn_name, "unboxed")) ~pass:"native_map_inline" ();
        extra_fns := { fn with Tir.fn_name = unboxed_name } :: !extra_fns
      end;
      Some { Tir.v_name = unboxed_name; v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr }
    | _ -> None

(** Int-family counterpart of [is_all_float_signature]: every callback param
    after [$clo], and the return, is concretely [Int]. *)
let is_all_int_signature (fn : Tir.fn_def) : bool =
  fn.Tir.fn_ret_ty = Tir.TInt
  && (match fn.Tir.fn_params with
      | _clo :: rest -> rest <> [] && List.for_all (fun (p : Tir.var) -> p.Tir.v_ty = Tir.TInt) rest
      | [] -> false)

(** Decide whether a fold over [target_name] with callback [apply_var] takes the
    inline loop, and with which callee. [Some (unboxed, callee)] or [None] (keep
    the runtime fold).
    - Float widths: only via the unboxed clone, i.e. an all-Float
      [(acc, elem) -> acc] callback. A boxed Float fold would need the runtime's
      per-element box and accumulator-release dance; not worth reproducing.
    - Int widths: an all-Int callback, called through the ordinary (tagged ptr)
      apply fn exactly like the Int map loop; LLVM cancels the tag round trip
      once it inlines the callee. *)
let fold_callback_kind (apply_fns : (string, Tir.fn_def) Hashtbl.t)
    (extra_fns : Tir.fn_def list ref) (target_name : string) (apply_var : Tir.var)
    : (bool * Tir.var) option =
  if target_name = "native_float_arr_fold" || target_name = "native_f32_arr_fold" then
    Option.map (fun v -> (true, v))
      (try_unboxed_variant apply_fns extra_fns target_name apply_var)
  else
    match Hashtbl.find_opt apply_fns apply_var.Tir.v_name with
    | Some fn when is_all_int_signature fn -> Some (false, apply_var)
    | _ -> None

(** Count AVar occurrences of [name] in [e]. Does not descend into a scope
    that rebinds [name] (compiler-synthesized temp names never collide with
    themselves in practice, but this keeps the check honest). *)
let rec count_uses (name : string) (e : Tir.expr) : int =
  let ca a = match a with Tir.AVar v when v.Tir.v_name = name -> 1 | _ -> 0 in
  let cas args = List.fold_left (fun acc a -> acc + ca a) 0 args in
  match e with
  | Tir.EAtom a -> ca a
  | Tir.EApp (f, args) -> (if f.Tir.v_name = name then 1 else 0) + cas args
  | Tir.ECallPtr (f, args) -> ca f + cas args
  | Tir.ELet (v, e1, e2) ->
    count_uses name e1 + (if v.Tir.v_name = name then 0 else count_uses name e2)
  | Tir.ELetRec (fns, body) ->
    List.fold_left (fun acc fn -> acc + count_uses name fn.Tir.fn_body) 0 fns
    + count_uses name body
  | Tir.ECase (a, brs, def) ->
    ca a
    + List.fold_left (fun acc (br : Tir.branch) -> acc + count_uses name br.Tir.br_body) 0 brs
    + (match def with Some e -> count_uses name e | None -> 0)
  | Tir.ETuple atoms -> cas atoms
  | Tir.ERecord fields -> List.fold_left (fun acc (_, a) -> acc + ca a) 0 fields
  | Tir.EField (a, _) -> ca a
  | Tir.EUpdate (a, fields) -> ca a + List.fold_left (fun acc (_, a) -> acc + ca a) 0 fields
  | Tir.EAlloc (_, args) | Tir.EStackAlloc (_, args) -> cas args
  | Tir.EAllocHole (tok, _, args, _) ->
    (match tok with Some a -> ca a | None -> 0) + cas args
  | Tir.ESetField (o, _, v) -> ca o + ca v
  | Tir.EFree a -> ca a
  | Tir.EIncRC a | Tir.EAtomicIncRC a -> ca a
  | Tir.EDecRC a | Tir.EAtomicDecRC a -> ca a
  | Tir.EReuse (a, _, args) -> ca a + cas args
  | Tir.ESeq (e1, e2) -> count_uses name e1 + count_uses name e2

(** Find the map-builtin name at the single occurrence of [v_name] as the
    2nd argument of a target call, if that's where it is. *)
let rec find_target_call (v_name : string) (e : Tir.expr) : string option =
  match e with
  | Tir.EApp (f, [ _; Tir.AVar v2 ])
    when v2.Tir.v_name = v_name && List.mem f.Tir.v_name target_map_names ->
    Some f.Tir.v_name
  | Tir.ELet (_, e1, e2) ->
    (match find_target_call v_name e1 with Some _ as r -> r | None -> find_target_call v_name e2)
  | Tir.ELetRec (fns, body) ->
    (match List.find_map (fun fn -> find_target_call v_name fn.Tir.fn_body) fns with
     | Some _ as r -> r
     | None -> find_target_call v_name body)
  | Tir.ECase (_, brs, def) ->
    (match List.find_map (fun (br : Tir.branch) -> find_target_call v_name br.Tir.br_body) brs with
     | Some _ as r -> r
     | None -> (match def with Some e -> find_target_call v_name e | None -> None))
  | Tir.ESeq (e1, e2) ->
    (match find_target_call v_name e1 with Some _ as r -> r | None -> find_target_call v_name e2)
  | _ -> None

(** Replace the single EApp(target_name, [arr; AVar v_name]) node with
    EApp(inline_name, [arr; AVar apply_var]). [apply_var] may be the
    original boxed apply fn, or (when [unboxed]) its unboxed clone from
    [try_unboxed_variant] — either way this just wires up the reference;
    the caller decides which one. *)
let rec subst_call ~unboxed (target_name : string) (v_name : string) (apply_var : Tir.var)
    (e : Tir.expr) : Tir.expr =
  let go = subst_call ~unboxed target_name v_name apply_var in
  match e with
  | Tir.EApp (f, [ arr; Tir.AVar v2 ])
    when v2.Tir.v_name = v_name && f.Tir.v_name = target_name ->
    Tir.EApp ({ f with Tir.v_name = inline_name_of ~unboxed target_name }, [ arr; Tir.AVar apply_var ])
  | Tir.ELet (v, e1, e2) -> Tir.ELet (v, go e1, go e2)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun fn -> { fn with Tir.fn_body = go fn.Tir.fn_body }) fns, go body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a, List.map (fun (br : Tir.branch) -> { br with Tir.br_body = go br.Tir.br_body }) brs,
               Option.map go def)
  | Tir.ESeq (e1, e2) -> Tir.ESeq (go e1, go e2)
  | other -> other

(** Same search as [find_target_call], but also returns the matched call's
    closure-argument [Tir.var] record (with its real TIR type) — the P10
    Phase 2c capturing-closure rewrite below needs the actual var, not just
    its name, to build a well-typed replacement atom. *)
let rec find_target_call_var (v_name : string) (e : Tir.expr) : (string * Tir.var) option =
  match e with
  | Tir.EApp (f, [ _; Tir.AVar v2 ])
    when v2.Tir.v_name = v_name && List.mem f.Tir.v_name target_map_names ->
    Some (f.Tir.v_name, v2)
  | Tir.ELet (_, e1, e2) ->
    (match find_target_call_var v_name e1 with Some _ as r -> r | None -> find_target_call_var v_name e2)
  | Tir.ELetRec (fns, body) ->
    (match List.find_map (fun fn -> find_target_call_var v_name fn.Tir.fn_body) fns with
     | Some _ as r -> r
     | None -> find_target_call_var v_name body)
  | Tir.ECase (_, brs, def) ->
    (match List.find_map (fun (br : Tir.branch) -> find_target_call_var v_name br.Tir.br_body) brs with
     | Some _ as r -> r
     | None -> (match def with Some e -> find_target_call_var v_name e | None -> None))
  | Tir.ESeq (e1, e2) ->
    (match find_target_call_var v_name e1 with Some _ as r -> r | None -> find_target_call_var v_name e2)
  | _ -> None

(** P10 Phase 2c — like [subst_call], but for a CAPTURING closure: replaces
    EApp(target_name, [arr; AVar v_name]) with a 3-arg inline call that also
    passes the real closure pointer [clo_var] through, instead of dropping
    it. Never touches anything else — the allocation, alias-copy lets, and
    any RC ops around them are the caller's problem to leave alone (and it
    does; see the capturing arm in [rewrite_expr]). *)
let rec subst_call_capturing ~unboxed (target_name : string) (v_name : string)
    (apply_var : Tir.var) (clo_var : Tir.var) (e : Tir.expr) : Tir.expr =
  let go = subst_call_capturing ~unboxed target_name v_name apply_var clo_var in
  match e with
  | Tir.EApp (f, [ arr; Tir.AVar v2 ])
    when v2.Tir.v_name = v_name && f.Tir.v_name = target_name ->
    Tir.EApp ({ f with Tir.v_name = inline_name_of ~unboxed target_name },
              [ arr; Tir.AVar apply_var; Tir.AVar clo_var ])
  | Tir.ELet (v, e1, e2) -> Tir.ELet (v, go e1, go e2)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun fn -> { fn with Tir.fn_body = go fn.Tir.fn_body }) fns, go body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a, List.map (fun (br : Tir.branch) -> { br with Tir.br_body = go br.Tir.br_body }) brs,
               Option.map go def)
  | Tir.ESeq (e1, e2) -> Tir.ESeq (go e1, go e2)
  | other -> other

(* ── map2 (two-array) counterparts of the four functions above ──────────
   Same searches/substitutions, just matching a 3-arg call
   EApp(f, [arr1; arr2; AVar v_name]) — the closure sits in the LAST
   position after two leading NativeArray args, instead of the 2nd of
   exactly two. *)

(** map2 counterpart of [find_target_call]. *)
let rec find_target_call2 (v_name : string) (e : Tir.expr) : string option =
  match e with
  | Tir.EApp (f, [ _; _; Tir.AVar v3 ])
    when v3.Tir.v_name = v_name && List.mem f.Tir.v_name target_map2_names ->
    Some f.Tir.v_name
  | Tir.ELet (_, e1, e2) ->
    (match find_target_call2 v_name e1 with Some _ as r -> r | None -> find_target_call2 v_name e2)
  | Tir.ELetRec (fns, body) ->
    (match List.find_map (fun fn -> find_target_call2 v_name fn.Tir.fn_body) fns with
     | Some _ as r -> r
     | None -> find_target_call2 v_name body)
  | Tir.ECase (_, brs, def) ->
    (match List.find_map (fun (br : Tir.branch) -> find_target_call2 v_name br.Tir.br_body) brs with
     | Some _ as r -> r
     | None -> (match def with Some e -> find_target_call2 v_name e | None -> None))
  | Tir.ESeq (e1, e2) ->
    (match find_target_call2 v_name e1 with Some _ as r -> r | None -> find_target_call2 v_name e2)
  | _ -> None

(** map2 counterpart of [subst_call]. *)
let rec subst_call2 ~unboxed (target_name : string) (v_name : string) (apply_var : Tir.var)
    (e : Tir.expr) : Tir.expr =
  let go = subst_call2 ~unboxed target_name v_name apply_var in
  match e with
  | Tir.EApp (f, [ arr1; arr2; Tir.AVar v3 ])
    when v3.Tir.v_name = v_name && f.Tir.v_name = target_name ->
    Tir.EApp ({ f with Tir.v_name = inline_name_of ~unboxed target_name }, [ arr1; arr2; Tir.AVar apply_var ])
  | Tir.ELet (v, e1, e2) -> Tir.ELet (v, go e1, go e2)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun fn -> { fn with Tir.fn_body = go fn.Tir.fn_body }) fns, go body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a, List.map (fun (br : Tir.branch) -> { br with Tir.br_body = go br.Tir.br_body }) brs,
               Option.map go def)
  | Tir.ESeq (e1, e2) -> Tir.ESeq (go e1, go e2)
  | other -> other

(** map2 counterpart of [find_target_call_var]. *)
let rec find_target_call_var2 (v_name : string) (e : Tir.expr) : (string * Tir.var) option =
  match e with
  | Tir.EApp (f, [ _; _; Tir.AVar v3 ])
    when v3.Tir.v_name = v_name && List.mem f.Tir.v_name target_map2_names ->
    Some (f.Tir.v_name, v3)
  | Tir.ELet (_, e1, e2) ->
    (match find_target_call_var2 v_name e1 with Some _ as r -> r | None -> find_target_call_var2 v_name e2)
  | Tir.ELetRec (fns, body) ->
    (match List.find_map (fun fn -> find_target_call_var2 v_name fn.Tir.fn_body) fns with
     | Some _ as r -> r
     | None -> find_target_call_var2 v_name body)
  | Tir.ECase (_, brs, def) ->
    (match List.find_map (fun (br : Tir.branch) -> find_target_call_var2 v_name br.Tir.br_body) brs with
     | Some _ as r -> r
     | None -> (match def with Some e -> find_target_call_var2 v_name e | None -> None))
  | Tir.ESeq (e1, e2) ->
    (match find_target_call_var2 v_name e1 with Some _ as r -> r | None -> find_target_call_var2 v_name e2)
  | _ -> None

(** map2 counterpart of [subst_call_capturing] — the rewritten call becomes
    4-arg (arr1, arr2, apply_var, clo_var) instead of 3. *)
let rec subst_call_capturing2 ~unboxed (target_name : string) (v_name : string)
    (apply_var : Tir.var) (clo_var : Tir.var) (e : Tir.expr) : Tir.expr =
  let go = subst_call_capturing2 ~unboxed target_name v_name apply_var clo_var in
  match e with
  | Tir.EApp (f, [ arr1; arr2; Tir.AVar v3 ])
    when v3.Tir.v_name = v_name && f.Tir.v_name = target_name ->
    Tir.EApp ({ f with Tir.v_name = inline_name_of ~unboxed target_name },
              [ arr1; arr2; Tir.AVar apply_var; Tir.AVar clo_var ])
  | Tir.ELet (v, e1, e2) -> Tir.ELet (v, go e1, go e2)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun fn -> { fn with Tir.fn_body = go fn.Tir.fn_body }) fns, go body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a, List.map (fun (br : Tir.branch) -> { br with Tir.br_body = go br.Tir.br_body }) brs,
               Option.map go def)
  | Tir.ESeq (e1, e2) -> Tir.ESeq (go e1, go e2)
  | other -> other

(* ── fold counterparts of [find_target_call2] / [find_target_call_var2] ──
   Same trailing-closure 3-arg shape, matched against [target_fold_names]. *)

let rec find_target_call_fold (v_name : string) (e : Tir.expr) : string option =
  match e with
  | Tir.EApp (f, [ _; _; Tir.AVar v3 ])
    when v3.Tir.v_name = v_name && List.mem f.Tir.v_name target_fold_names ->
    Some f.Tir.v_name
  | Tir.ELet (_, e1, e2) ->
    (match find_target_call_fold v_name e1 with Some _ as r -> r | None -> find_target_call_fold v_name e2)
  | Tir.ELetRec (fns, body) ->
    (match List.find_map (fun fn -> find_target_call_fold v_name fn.Tir.fn_body) fns with
     | Some _ as r -> r
     | None -> find_target_call_fold v_name body)
  | Tir.ECase (_, brs, def) ->
    (match List.find_map (fun (br : Tir.branch) -> find_target_call_fold v_name br.Tir.br_body) brs with
     | Some _ as r -> r
     | None -> (match def with Some e -> find_target_call_fold v_name e | None -> None))
  | Tir.ESeq (e1, e2) ->
    (match find_target_call_fold v_name e1 with Some _ as r -> r | None -> find_target_call_fold v_name e2)
  | _ -> None

let rec find_target_call_var_fold (v_name : string) (e : Tir.expr) : (string * Tir.var) option =
  match e with
  | Tir.EApp (f, [ _; _; Tir.AVar v3 ])
    when v3.Tir.v_name = v_name && List.mem f.Tir.v_name target_fold_names ->
    Some (f.Tir.v_name, v3)
  | Tir.ELet (_, e1, e2) ->
    (match find_target_call_var_fold v_name e1 with Some _ as r -> r | None -> find_target_call_var_fold v_name e2)
  | Tir.ELetRec (fns, body) ->
    (match List.find_map (fun fn -> find_target_call_var_fold v_name fn.Tir.fn_body) fns with
     | Some _ as r -> r
     | None -> find_target_call_var_fold v_name body)
  | Tir.ECase (_, brs, def) ->
    (match List.find_map (fun (br : Tir.branch) -> find_target_call_var_fold v_name br.Tir.br_body) brs with
     | Some _ as r -> r
     | None -> (match def with Some e -> find_target_call_var_fold v_name e | None -> None))
  | Tir.ESeq (e1, e2) ->
    (match find_target_call_var_fold v_name e1 with Some _ as r -> r | None -> find_target_call_var_fold v_name e2)
  | _ -> None

(* fn_name -> fn_def, restricted to apply wrappers (FnApply) taking either
   ($clo, one original param) -- map's unary callback -- or ($clo, two
   original params) -- map2's binary callback, e.g. `fn (a, b) -> a + b`.
   Arity compatibility with the actual call site (map vs map2) is enforced
   separately by which target-call shape [rewrite_expr] finds; a 3-param
   entry here simply never matches the 2-arg map call shape and vice versa. *)
let apply_fn_table (m : Tir.tir_module) : (string, Tir.fn_def) Hashtbl.t =
  let t = Hashtbl.create 16 in
  List.iter (fun fn ->
      if fn.Tir.fn_kind = Tir.FnApply
      && (List.length fn.Tir.fn_params = 2 || List.length fn.Tir.fn_params = 3) then
        Hashtbl.replace t fn.Tir.fn_name fn)
    m.Tir.tm_fns;
  t

(* Cprop deliberately never propagates closure-typed copies (see
   Cprop.avar_env's TFn exclusion — ECallPtr dispatch is name-sensitive in
   llvm_emit), so a closure allocation used exactly once still reaches this
   pass through one or more transparent `let f = clo in ...` copies rather
   than being referenced directly.  Walk past a chain of those before doing
   the eligibility check, so [effective_name] is the name actually used at
   the call site.

   Perceus also frequently inserts an unrelated RC op (e.g. `inc_rc arr;`
   for some OTHER live variable, not the closure) as an `ESeq` between the
   alloc and the alias-let — e.g. when the array being mapped is used again
   later, such as in a self-recursive loop that both maps `arr` and passes
   `arr` on to its own tail call.  See past it too, but only when it does
   not itself mention [name]: an RC op on the closure var being tracked
   (rather than some other var) would mean our "used exactly once" analysis
   can't just skip over it, so bail out of peeling in that case instead of
   risking a miscount. Every wrapper seen past stays exactly where it was
   — dropping or reordering one would be an RC correctness bug (UAF /
   premature free), not just a missed optimization.

   [remove_alias_chain] returns the final alias name and [e] with every
   alias let of the chain removed in place, everything else kept as is.
   The chain can also sit INSIDE a let's right-hand side, which is what
   Perceus emits since the map builtins BORROW their array (2026-10-06,
   specs/progress/2026-10-06-nativearray-builtins-leak-their-argument.md):
   the array's drop follows the call, so the call lands in the RHS of a let
   whose body holds that drop,

     let $clo = alloc .. in
     let r = (let f = $clo in native_*_arr_map(arr, f)) in
     dec_rc arr;
     r

   A let is entered on the side that mentions [name], and only when the
   other side does not mention it. *)
let rec remove_alias_chain (name : string) (e : Tir.expr) : string * Tir.expr =
  match e with
  | Tir.ELet (v2, Tir.EAtom (Tir.AVar v3), cont) when v3.Tir.v_name = name ->
    remove_alias_chain v2.Tir.v_name cont
  | Tir.ESeq (other, cont) when count_uses name other = 0 ->
    let (final_name, cont') = remove_alias_chain name cont in
    (final_name, Tir.ESeq (other, cont'))
  | Tir.ELet (r, rhs, body)
    when r.Tir.v_name <> name && count_uses name body = 0 && count_uses name rhs > 0 ->
    let (final_name, rhs') = remove_alias_chain name rhs in
    (final_name, Tir.ELet (r, rhs', body))
  | Tir.ELet (r, rhs, body)
    when r.Tir.v_name <> name && count_uses name rhs = 0 && count_uses name body > 0 ->
    let (final_name, body') = remove_alias_chain name body in
    (final_name, Tir.ELet (r, rhs, body'))
  | _ -> (name, e)

let rec rewrite_expr (apply_fns : (string, Tir.fn_def) Hashtbl.t)
    (extra_fns : Tir.fn_def list ref) (e : Tir.expr) : Tir.expr =
  let rewrite_expr = rewrite_expr apply_fns extra_fns in
  match e with
  | Tir.ELet (v, (Tir.EAlloc (Tir.TCon (_clo_name, []), [ Tir.AVar apply_var ]) as alloc_e), rest) ->
    (* Rewrite the continuation ONCE, then peel the alias chain off the
       rewritten tree (the same order as the capturing arm below). This arm
       used to rewrite [inner] for the eligibility check and then, when the
       closure was not eligible, rewrite [rest] AGAIN from scratch -- two
       full traversals per non-capturing closure let, so a function binding
       k such closures in a row cost 2^k traversals. ClusterNode.ops_stub
       (a record of ~34 `fn _ -> unsupported(...)` lambdas) made a main-less
       compile, where nothing prunes it, take minutes instead of seconds
       (PR #635's CI compiler shard timed out at 45 min). *)
    let rest' = rewrite_expr rest in
    let (effective_name, inner') = remove_alias_chain v.Tir.v_name rest' in
    let eligible =
      Hashtbl.mem apply_fns apply_var.Tir.v_name
      && count_uses effective_name inner' = 1
    in
    if not eligible then Tir.ELet (v, alloc_e, rest')
    else
      (* Float-boxing Stage 4, Option B: an all-Float callback (no
         captures here, so nothing to check besides the signature) gets
         an unboxed clone instead of the boxed apply_var — see
         [try_unboxed_variant]. Anything else (Int, or a still-generic
         signature) keeps the existing boxed reference. Shared between the
         map and map2 shapes below since eligibility only depends on the
         apply fn itself, not which call matched. *)
      let unboxed_pair target_name =
        match try_unboxed_variant apply_fns extra_fns target_name apply_var with
        | Some v -> (true, v)
        | None -> (false, apply_var)
      in
      (match find_target_call effective_name inner' with
       | Some target_name ->
         let (unboxed, call_var) = unboxed_pair target_name in
         (* [inner'] still holds every non-alias item of [rest'] in place. *)
         subst_call ~unboxed target_name effective_name call_var inner'
       | None ->
         match find_target_call2 effective_name inner' with
         | Some target_name ->
           let (unboxed, call_var) = unboxed_pair target_name in
           subst_call2 ~unboxed target_name effective_name call_var inner'
         | None ->
           match find_target_call_fold effective_name inner' with
           | Some target_name ->
             (match fold_callback_kind apply_fns extra_fns target_name apply_var with
              | Some (unboxed, call_var) ->
                (* Same arg shape as map2: [acc; arr; clo] -> [acc; arr; apply]. *)
                subst_call2 ~unboxed target_name effective_name call_var inner'
              | None -> Tir.ELet (v, alloc_e, rest'))
           | None -> Tir.ELet (v, alloc_e, rest'))
  (* P10 Phase 2c — a CAPTURING closure (one or more free vars, so the
     EAlloc's arg list is [apply_fn_ptr; fv0; fv1; ...] rather than the
     singleton list above): the closure struct is a real, live value that
     genuinely needs to exist at the call site (the apply body loads its
     free vars from it), so — unlike the non-capturing case — nothing
     upstream is stripped. Only the terminal call itself is rewritten, in
     place, to pass the closure pointer through as a real 3rd argument.
     Same eligibility bar as above (closure used exactly once, precisely as
     the map call's 2nd arg): a closure reused elsewhere, or one whose
     alias chain never reaches a bare map call, is left completely alone,
     same fallback as ever. *)
  | Tir.ELet (v, (Tir.EAlloc (Tir.TCon (_clo_name, []), Tir.AVar apply_var :: (_ :: _)) as alloc_e), rest) ->
    let rest' = rewrite_expr rest in
    let (effective_name, inner) = remove_alias_chain v.Tir.v_name rest' in
    (* Count on [inner] (the tree with the alias-copy let(s) already peeled
       off), NOT on [rest'] directly: count_uses's ELet case treats a
       rebinding of the tracked name as "stop counting — this is a distinct
       shadowed variable now", which is exactly wrong when the "rebinding"
       in question is [effective_name]'s OWN alias-let sitting at the head
       of [rest'] — that would zero out the real use further down before
       ever reaching it. [inner] has already had that alias-let stripped
       (by the same [remove_alias_chain] call above), so no such node
       remains to trip the guard. *)
    let eligible =
      Hashtbl.mem apply_fns apply_var.Tir.v_name
      && count_uses effective_name inner = 1
    in
    if not eligible then Tir.ELet (v, alloc_e, rest')
    else
      (* Same Option B treatment as the non-capturing arm above; the
         closure pointer itself ([clo_var]) is unaffected either way —
         captured free vars are stored/loaded at their own concrete
         type in the closure struct already (never boxed), regardless
         of which apply-fn variant reads them. *)
      let unboxed_pair target_name =
        match try_unboxed_variant apply_fns extra_fns target_name apply_var with
        | Some v -> (true, v)
        | None -> (false, apply_var)
      in
      (match find_target_call_var effective_name rest' with
       | Some (target_name, clo_var) ->
         let (unboxed, call_var) = unboxed_pair target_name in
         Tir.ELet (v, alloc_e, subst_call_capturing ~unboxed target_name effective_name call_var clo_var rest')
       | None ->
         match find_target_call_var2 effective_name rest' with
         | Some (target_name, clo_var) ->
           let (unboxed, call_var) = unboxed_pair target_name in
           Tir.ELet (v, alloc_e, subst_call_capturing2 ~unboxed target_name effective_name call_var clo_var rest')
         | None ->
           match find_target_call_var_fold effective_name rest' with
           | Some (target_name, clo_var) ->
             (match fold_callback_kind apply_fns extra_fns target_name apply_var with
              | Some (unboxed, call_var) ->
                Tir.ELet (v, alloc_e,
                          subst_call_capturing2 ~unboxed target_name effective_name call_var clo_var rest')
              | None -> Tir.ELet (v, alloc_e, rest'))
           | None -> Tir.ELet (v, alloc_e, rest'))
  | Tir.ELet (v, e1, e2) -> Tir.ELet (v, rewrite_expr e1, rewrite_expr e2)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun fn -> { fn with Tir.fn_body = rewrite_expr fn.Tir.fn_body }) fns,
                 rewrite_expr body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a, List.map (fun (br : Tir.branch) -> { br with Tir.br_body = rewrite_expr br.Tir.br_body }) brs,
               Option.map rewrite_expr def)
  | Tir.ESeq (e1, e2) -> Tir.ESeq (rewrite_expr e1, rewrite_expr e2)
  | other -> other

module Closures = Map.Make (String)

(* The single-use rewrite above can discard a closure allocation or its
   aliases. When an extent check consumes the callback in one arm and drops
   it in the other (as in Gpu.map2), keep those bindings and specialize the
   call in place. The unboxed loop consumes the reference for a capturing
   callback. A capture-free callback can be released once before entering
   the same null-closure loop used by the single-use rewrite. *)
let rewrite_retained_f32_map2 apply_fns extra_fns =
  let rec go known = function
    | Tir.ELet (v, rhs, body) ->
      let rhs = go known rhs in
      let closure = match rhs with
        | Tir.EAlloc (Tir.TCon (name, []), Tir.AVar apply :: captures)
        | Tir.EStackAlloc (Tir.TCon (name, []), Tir.AVar apply :: captures)
          when Tir_names.is_clo_struct name && Hashtbl.mem apply_fns apply.Tir.v_name ->
          Some (apply, captures <> [])
        | Tir.EAtom (Tir.AVar alias) -> Closures.find_opt alias.Tir.v_name known
        | _ -> None
      in
      let known = Closures.update v.Tir.v_name (fun _ -> closure) known in
      Tir.ELet (v, rhs, go known body)
    | Tir.ECase (value, branches, default) ->
      let branch (br : Tir.branch) =
        let known = List.fold_left (fun env v -> Closures.remove v.Tir.v_name env)
            known br.Tir.br_vars in
        { br with Tir.br_body = go known br.Tir.br_body }
      in
      Tir.ECase (value, List.map branch branches, Option.map (go known) default)
    | Tir.ESeq (first, second) -> Tir.ESeq (go known first, go known second)
    | Tir.EApp (callee, [left; right; Tir.AVar closure as callback]) as call
      when callee.Tir.v_name = "native_f32_arr_map2" ->
      (match Closures.find_opt closure.Tir.v_name known with
       | None -> call
       | Some (apply, captures) ->
         match try_unboxed_variant apply_fns extra_fns callee.Tir.v_name apply with
         | None -> call
         | Some unboxed ->
           let callee = { callee with Tir.v_name = inline_name_of ~unboxed:true callee.Tir.v_name } in
           let args = [left; right; Tir.AVar unboxed] in
           let fn = Hashtbl.find apply_fns apply.Tir.v_name in
           match fn.Tir.fn_params with
           | clo :: _ when not captures && count_uses clo.Tir.v_name fn.Tir.fn_body = 0 ->
             Tir.ESeq (Tir.EDecRC callback, Tir.EApp (callee, args))
           | _ -> Tir.EApp (callee, args @ [callback]))
    | other -> other
  in
  go Closures.empty

(* ── Sum-map peephole (2026-10-06, phase C of
   specs/plans/2026-09-28-nativearray-fusion-plan.md) ──────────────────────

   After [rewrite_expr], a sum over a map that became an inline loop has
   this shape (the map builtins borrow their array, and Perceus drops the
   intermediate right after the sum, which only borrows it too):

     let t = (..lets and RC ops..; __native_<w>_arr_map(2)_inline[_unboxed](args)) in
     ..
       let r = native_<w>_arr_sum(t) in
       dec_rc t;
       k
     ..

   where [t] has exactly those two uses. It becomes

     let t' = (..same..; __native_<w>_arr_summap(2)_inline[_unboxed](args)) in
     ..
       let r = t' in
       k
     ..

   one loop, no intermediate array, so its allocation and its drop both go.
   The closure's reference moves with the arguments unchanged, and the
   arrays are borrowed by both loops alike. Computing the sum where the map
   was computed is safe: the sum has no effect and cannot fail, and the map
   (with its callback's effects) ran there anyway. The sum binding is looked
   for only along lets, sequences and case arms, never inside a lambda, where
   it could run any number of times.

   Only the two callee shapes the fold loop also uses are taken: an Int
   family map (tagged ptr ABI) or a Float family map through the unboxed
   clone. A Float map still on the boxed path keeps the separate loops.
   [Fusion.run_nativearr] has already composed any map chain feeding the
   sum, so [sum(map(map(a, f), g))] arrives here as one map. *)
let sum_map_widths =
  [ "native_int_arr"; "native_float_arr"; "native_f32_arr"; "native_i32_arr"; "native_u8_arr" ]

(** [(summap inline name, sum builtin)] for a map/map2 inline-loop name the
    peephole may fuse. *)
let summap_name_of (map_inline : string) : (string * string) option =
  let has_suffix suf s =
    let ls = String.length suf and ln = String.length s in
    ln >= ls && String.sub s (ln - ls) ls = suf
  in
  let strip_suffix suf s = String.sub s 0 (String.length s - String.length suf) in
  if String.length map_inline < 2 || String.sub map_inline 0 2 <> "__" then None
  else
    let rest = String.sub map_inline 2 (String.length map_inline - 2) in
    let (rest, unboxed) =
      if has_suffix "_unboxed" rest then (strip_suffix "_unboxed" rest, true) else (rest, false) in
    let split =
      if has_suffix "_map2_inline" rest then Some (strip_suffix "_map2_inline" rest, "_summap2_inline")
      else if has_suffix "_map_inline" rest then Some (strip_suffix "_map_inline" rest, "_summap_inline")
      else None in
    match split with
    | Some (prefix, sfx) when List.mem prefix sum_map_widths ->
      let float_family = prefix = "native_float_arr" || prefix = "native_f32_arr" in
      if float_family <> unboxed then None
      else Some ("__" ^ prefix ^ sfx ^ (if unboxed then "_unboxed" else ""), prefix ^ "_sum")
    | _ -> None

let is_drop_of (t : Tir.var) : Tir.expr -> bool = function
  | Tir.EDecRC (Tir.AVar v) | Tir.EAtomicDecRC (Tir.AVar v) | Tir.EFree (Tir.AVar v) ->
    v.Tir.v_name = t.Tir.v_name
  | _ -> false

(** The map-inline call a let RHS returns, through its own lets and
    sequences, with a function rebuilding the RHS around a replacement call
    of the given result type. Also takes the shape Perceus leaves when the
    mapped array dies at the call, the result bound and returned after the
    array's drop:

      let x = __..._map_inline(a, f) in dec_rc a; x *)
let rec tail_map_call (e : Tir.expr)
  : (Tir.var * Tir.atom list * (Tir.ty -> Tir.expr -> Tir.expr)) option =
  let rec returns_after_rc (x : Tir.var) = function
    | Tir.EAtom (Tir.AVar y) -> y.Tir.v_name = x.Tir.v_name
    | Tir.ESeq ((Tir.EDecRC _ | Tir.EAtomicDecRC _ | Tir.EIncRC _ | Tir.EAtomicIncRC _ | Tir.EFree _) as op, b) ->
      count_uses x.Tir.v_name op = 0 && returns_after_rc x b
    | _ -> false
  in
  match e with
  | Tir.EApp (mv, margs) when summap_name_of mv.Tir.v_name <> None ->
    Some (mv, margs, fun _ c -> c)
  | Tir.ELet (x, Tir.EApp (mv, margs), b)
    when summap_name_of mv.Tir.v_name <> None && returns_after_rc x b ->
    let retype ty = function
      | Tir.EAtom (Tir.AVar y) -> Tir.EAtom (Tir.AVar { y with Tir.v_ty = ty })
      | other -> other in
    let rec retype_tail ty = function
      | Tir.ESeq (op, b) -> Tir.ESeq (op, retype_tail ty b)
      | other -> retype ty other in
    Some (mv, margs, fun ty c -> Tir.ELet ({ x with Tir.v_ty = ty }, c, retype_tail ty b))
  | Tir.ELet (x, r, b) ->
    Option.map (fun (mv, a, k) -> (mv, a, fun ty c -> Tir.ELet (x, r, k ty c))) (tail_map_call b)
  | Tir.ESeq (a, b) ->
    Option.map (fun (mv, args, k) -> (mv, args, fun ty c -> Tir.ESeq (a, k ty c))) (tail_map_call b)
  | _ -> None

(** Replace the one [let r = sum_b(t) in drop t; k] in [e] by
    [let r = t' in k]; [None] when it is not found along lets, sequences and
    case arms. *)
let rec replace_sum_of (t : Tir.var) (sum_b : string) (t' : Tir.var) (e : Tir.expr)
  : Tir.expr option =
  let go = replace_sum_of t sum_b t' in
  match e with
  | Tir.ELet (r, Tir.EApp (sv, [ Tir.AVar t1 ]), Tir.ESeq (drop, k))
    when sv.Tir.v_name = sum_b && t1.Tir.v_name = t.Tir.v_name && is_drop_of t drop ->
    Some (Tir.ELet (r, Tir.EAtom (Tir.AVar t'), k))
  | Tir.ELet (x, rhs, body) when x.Tir.v_name <> t.Tir.v_name ->
    (match go rhs with
     | Some rhs' -> Some (Tir.ELet (x, rhs', body))
     | None -> Option.map (fun b -> Tir.ELet (x, rhs, b)) (go body))
  | Tir.ESeq (a, b) ->
    (match go a with
     | Some a' -> Some (Tir.ESeq (a', b))
     | None -> Option.map (fun b' -> Tir.ESeq (a, b')) (go b))
  | Tir.ECase (a, brs, def) ->
    let rec over acc = function
      | [] -> None
      | (br : Tir.branch) :: rest ->
        (match go br.Tir.br_body with
         | Some b' -> Some (List.rev_append acc ({ br with Tir.br_body = b' } :: rest))
         | None -> over (br :: acc) rest)
    in
    (match over [] brs with
     | Some brs' -> Some (Tir.ECase (a, brs', def))
     | None ->
       (match def with
        | Some d -> Option.map (fun d' -> Tir.ECase (a, brs, Some d')) (go d)
        | None -> None))
  | _ -> None

let rec fuse_sum_map (e : Tir.expr) : Tir.expr =
  match e with
  | Tir.ELet (t, rhs, body) ->
    let rhs = fuse_sum_map rhs in
    let body = fuse_sum_map body in
    let fused =
      match tail_map_call rhs with
      | Some (mv, margs, rebuild) when count_uses t.Tir.v_name body = 2 ->
        let (sname, sum_b) = Option.get (summap_name_of mv.Tir.v_name) in
        let sum_ty =
          if sum_b = "native_float_arr_sum" || sum_b = "native_f32_arr_sum" then Tir.TFloat
          else Tir.TInt in
        let t' = { t with Tir.v_name = t.Tir.v_name ^ "$summap"; v_ty = sum_ty } in
        (match replace_sum_of t sum_b t' body with
         | Some body' ->
           Some (Tir.ELet (t', rebuild sum_ty (Tir.EApp ({ mv with Tir.v_name = sname }, margs)), body'))
         | None -> None)
      | _ -> None
    in
    (match fused with Some e' -> e' | None -> Tir.ELet (t, rhs, body))
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun fn -> { fn with Tir.fn_body = fuse_sum_map fn.Tir.fn_body }) fns,
                 fuse_sum_map body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a, List.map (fun (br : Tir.branch) -> { br with Tir.br_body = fuse_sum_map br.Tir.br_body }) brs,
               Option.map fuse_sum_map def)
  | Tir.ESeq (e1, e2) -> Tir.ESeq (fuse_sum_map e1, fuse_sum_map e2)
  | other -> other

(* Match the two length reads and the equality test emitted by Gpu.map2.
   The true arm can pass the already-checked length to the unboxed loop
   for those same arrays. Drop a known length at any shadowing binder. *)
let reuse_f32_map2_length expr =
  let open Tir in
  let hide v known =
    List.filter (fun (left, right, len) ->
        v.v_name <> left && v.v_name <> right && v.v_name <> len.v_name) known
  in
  let rec go known = function
    | ELet (left_len, (EApp (left_length, [AVar left]) as read_left),
        ELet (right_len, (EApp (right_length, [AVar right]) as read_right),
          ELet (test, (EApp (eq, [AVar a; AVar b]) as compare),
            ECase (AVar cond, [{ br_tag; br_vars = []; br_body } as yes], no))))
      when left_length.v_name = "native_f32_arr_length"
        && right_length.v_name = "native_f32_arr_length"
        && eq.v_name = "==" && a.v_name = left_len.v_name && b.v_name = right_len.v_name
        && test.v_name = cond.v_name && test.v_ty = TBool
        && br_tag = Tir_names.synthetic_true_tag
        && left_len.v_name <> right_len.v_name && left_len.v_name <> test.v_name
        && not (List.exists (fun v -> v.v_name = left.v_name || v.v_name = right.v_name)
                  [left_len; right_len; test]) ->
      let guard_known = List.fold_right hide [left_len; right_len; test] known in
      let yes = { yes with br_body = go ((left.v_name, right.v_name, left_len) :: guard_known) br_body } in
      ELet (left_len, read_left,
        ELet (right_len, read_right,
          ELet (test, compare, ECase (AVar cond, [yes], Option.map (go guard_known) no))))
    | ELet (v, rhs, body) ->
      ELet (v, go known rhs, go (hide v known) body)
    | ECase (value, branches, default) ->
      let branch br =
        { br with br_body = go (List.fold_right hide br.br_vars known) br.br_body }
      in
      ECase (value, List.map branch branches, Option.map (go known) default)
    | ESeq (first, second) -> ESeq (go known first, go known second)
    | EApp (callee, (AVar left :: AVar right :: _ as args)) as call
      when callee.v_name = inline_name_of ~unboxed:true "native_f32_arr_map2" ->
      (match List.find_opt (fun (a, b, _) ->
           (a = left.v_name && b = right.v_name) || (a = right.v_name && b = left.v_name)) known with
       | Some (_, _, len) ->
         EApp ({ callee with v_name = Tir_names.f32_map2_known_length }, args @ [AVar len])
       | None -> call)
    | other -> other
  in
  go [] expr

(** [~sum_map:false] ([MARCH_NO_NATIVEARR_FUSION=1], via [Contract_pipeline])
    skips the sum-map peephole; the map/map2/fold inline loops are unaffected. *)
let run ?(sum_map = true) (m : Tir.tir_module) : Tir.tir_module =
  let apply_fns = apply_fn_table m in
  let extra_fns = ref [] in
  let new_fns = List.map (Reuse_probe.fn_ "fn" @@ fun fn ->
      let body = rewrite_expr apply_fns extra_fns fn.Tir.fn_body in
      let body = rewrite_retained_f32_map2 apply_fns extra_fns body in
      let body = if sum_map then fuse_sum_map body else body in
      let body = reuse_f32_map2_length body in
      { fn with Tir.fn_body = body }) m.Tir.tm_fns in
  { m with Tir.tm_fns = new_fns @ !extra_fns }
