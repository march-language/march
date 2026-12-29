(** Algebraic simplification pass.
    Peephole rewrites on expression shape.
    All results remain in ANF; new operations are bound to fresh lets.
    Sets [~changed] on any rewrite. *)

(** True when [ty] is guaranteed to contain no float values.
    Conservative: [TCon] and [TVar] return false because the type definition
    may include float fields that are not visible at this point in the pipeline.
    Used to guard [x == x → true] / [x != x → false]: IEEE 754 mandates
    [NaN ≠ NaN], so those rewrites are unsound for any type containing a float. *)
let rec is_float_free = function
  | Tir.TInt | Tir.TBool | Tir.TString | Tir.TUnit -> true
  | Tir.TFloat                                       -> false
  | Tir.TTuple ts   -> List.for_all is_float_free ts
  | Tir.TRecord fds -> List.for_all (fun (_, t) -> is_float_free t) fds
  | Tir.TPtr _      -> true
  | Tir.TFn _       -> true   (* functions are never compared with == *)
  | Tir.TCon _      -> false  (* conservative: definition may contain float fields *)
  | Tir.TVar _      -> false  (* conservative: unknown *)

let mk_var name ty = { Tir.v_name = name; v_ty = ty; v_lin = Tir.Unr }

let rec simplify_expr ~user_not ~changed ~pre_perceus : Tir.expr -> Tir.expr = function
  (* x + 0 | 0 + x → x *)
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitInt 0)]) when f.Tir.v_name = "+" ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitInt 0); x]) when f.Tir.v_name = "+" ->
    changed := true; Tir.EAtom x

  (* x - 0 → x *)
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitInt 0)]) when f.Tir.v_name = "-" ->
    changed := true; Tir.EAtom x

  (* x - x → 0 (integer only, v_name equality; not float due to NaN) *)
  | Tir.EApp (f, [Tir.AVar a; Tir.AVar b])
    when f.Tir.v_name = "-" && a.Tir.v_name = b.Tir.v_name ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitInt 0))

  (* No `x * 2 → x + x` strength reduction: `*` and `+` panic on overflow
     with different messages ("attempt to multiply/add with overflow"), and
     the interpreter reports the multiply.  LLVM reduces the checked
     multiply itself. *)

  (* x * 1 | 1 * x → x *)
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitInt 1)]) when f.Tir.v_name = "*" ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitInt 1); x]) when f.Tir.v_name = "*" ->
    changed := true; Tir.EAtom x

  (* x * 0 | 0 * x → 0 (atoms are always pure in ANF) *)
  | Tir.EApp (f, [_x; Tir.ALit (March_ast.Ast.LitInt 0)]) when f.Tir.v_name = "*" ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitInt 0))
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitInt 0); _x]) when f.Tir.v_name = "*" ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitInt 0))

  (* x / 1 → x *)
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitInt 1)]) when f.Tir.v_name = "/" ->
    changed := true; Tir.EAtom x

  (* 0 / x → 0 only when x is a known non-zero literal *)
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitInt 0); Tir.ALit (March_ast.Ast.LitInt d)])
    when f.Tir.v_name = "/" && d <> 0 ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitInt 0))

  (* Float identities (IEEE 754 safe; no x -. x rule due to NaN).
     Signed zeros matter (#1185): `x +. 0.0` is NOT `x`, because
     `-0.0 +. 0.0 = +0.0`; the additive identity is `-0.0` (`x +. -0.0 = x`
     for every x, -0.0 included).  Dually `x -. 0.0 = x` holds but
     `x -. -0.0` (= `x +. 0.0`) does not.  OCaml float patterns compare with
     `=`, under which `0.0 = -0.0`, so the literal pattern alone can't tell
     the two apart: test the sign bit explicitly. *)
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitFloat z)])
    when f.Tir.v_name = "+." && z = 0.0 && Float.sign_bit z ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitFloat z); x])
    when f.Tir.v_name = "+." && z = 0.0 && Float.sign_bit z ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitFloat z)])
    when f.Tir.v_name = "-." && z = 0.0 && not (Float.sign_bit z) ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitFloat 1.0)]) when f.Tir.v_name = "*." ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitFloat 1.0); x]) when f.Tir.v_name = "*." ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitFloat 1.0)]) when f.Tir.v_name = "/." ->
    changed := true; Tir.EAtom x

  (* Boolean identities — x is always an atom (ANF), so no side effects dropped *)
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitBool true)]) when f.Tir.v_name = "&&" ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitBool true); x]) when f.Tir.v_name = "&&" ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitBool false)]) when f.Tir.v_name = "||" ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitBool false); x]) when f.Tir.v_name = "||" ->
    changed := true; Tir.EAtom x

  (* P15 — Boolean short-circuit absorber laws:
     x && false = false, false && x = false (x already bound, no side effects in ANF)
     x || true  = true,  true  || x = true  *)
  | Tir.EApp (f, [_x; Tir.ALit (March_ast.Ast.LitBool false)]) when f.Tir.v_name = "&&" ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool false))
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitBool false); _x]) when f.Tir.v_name = "&&" ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool false))
  | Tir.EApp (f, [_x; Tir.ALit (March_ast.Ast.LitBool true)]) when f.Tir.v_name = "||" ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool true))
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitBool true); _x]) when f.Tir.v_name = "||" ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool true))

  (* P15 — not with known argument: not true = false, not false = true *)
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitBool b)])
    when f.Tir.v_name = "not" && not user_not ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool (not b)))

  (* String identities x ++ "" → x and "" ++ x → x.
     These are ONLY sound BEFORE Perceus (guarded by [pre_perceus]).  Perceus
     treats `"" ++ x` as a concat that allocates a fresh owned string distinct
     from `x`, emitting a separate dec_rc for each; folding the concat to the
     bare atom `x` post-Perceus aliases the two while leaving both dec_rc ops in
     place — two decrements on one object → RC underflow / double-free.  Run
     pre-Perceus the value is not yet RC-tracked, so aliasing `x` is safe: RC is
     inserted once for `x` afterwards.  The post-Perceus Opt loop passes
     [pre_perceus=false] (the default) so this fold never fires there. *)
  | Tir.EApp (f, [x; Tir.ALit (March_ast.Ast.LitString "")])
    when pre_perceus && f.Tir.v_name = "++" ->
    changed := true; Tir.EAtom x
  | Tir.EApp (f, [Tir.ALit (March_ast.Ast.LitString ""); x])
    when pre_perceus && f.Tir.v_name = "++" ->
    changed := true; Tir.EAtom x

  (* Boolean conditional identities arising from guard desugaring / inlining *)

  (* if x then true else false → x *)
  | Tir.ECase (a,
      [{ Tir.br_tag; br_vars = []; br_body = Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool true)) }],
      Some (Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool false))))
    when br_tag = Tir_names.synthetic_true_tag ->
    changed := true; Tir.EAtom a

  (* if x then false else true → not x *)
  | Tir.ECase (a,
      [{ Tir.br_tag; br_vars = []; br_body = Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool false)) }],
      Some (Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool true))))
    when br_tag = Tir_names.synthetic_true_tag && not user_not ->
    changed := true;
    Tir.EApp (mk_var "not" (Tir.TFn ([Tir.TBool], Tir.TBool)), [a])

  (* x == x → true  (only for float-free types; IEEE 754 NaN ≠ NaN) *)
  | Tir.EApp (f, [Tir.AVar v1; Tir.AVar v2])
    when f.Tir.v_name = "=="
      && v1.Tir.v_name = v2.Tir.v_name
      && is_float_free v1.Tir.v_ty ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool true))

  (* x != x → false  (only for float-free types) *)
  | Tir.EApp (f, [Tir.AVar v1; Tir.AVar v2])
    when f.Tir.v_name = "!="
      && v1.Tir.v_name = v2.Tir.v_name
      && is_float_free v1.Tir.v_ty ->
    changed := true; Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool false))

  (* Recurse *)
  | Tir.ELet (v, rhs, body) ->
    Tir.ELet (v, simplify_expr ~user_not ~changed ~pre_perceus rhs,
              simplify_expr ~user_not ~changed ~pre_perceus body)
  | Tir.ECase (a, branches, default) ->
    Tir.ECase (a,
      List.map (fun b ->
        { b with Tir.br_body = simplify_expr ~user_not ~changed ~pre_perceus b.Tir.br_body }) branches,
      Option.map (simplify_expr ~user_not ~changed ~pre_perceus) default)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (
      List.map (fun fd ->
        { fd with Tir.fn_body = simplify_expr ~user_not ~changed ~pre_perceus fd.Tir.fn_body }) fns,
      simplify_expr ~user_not ~changed ~pre_perceus body)
  | Tir.ESeq (e1, e2) ->
    Tir.ESeq (simplify_expr ~user_not ~changed ~pre_perceus e1,
              simplify_expr ~user_not ~changed ~pre_perceus e2)
  | other -> other

(** [pre_perceus] enables rewrites that are only sound before RC insertion
    (currently the empty-string concat identities).  The post-Perceus Opt loop
    omits it (default [false]); the dedicated pre-Perceus pipeline step passes
    [~pre_perceus:true]. *)
(* As in [Fold]: one table per value of [user_not].  Neither is live in the
   pre-Perceus run, which is outside [Opt.run]. *)
let settled : unit Fn_memo.t = Fn_memo.create ()
let settled_user_not : unit Fn_memo.t = Fn_memo.create ()

let run ?(pre_perceus = false) ~changed (m : Tir.tir_module) : Tir.tir_module =
  (* A user top-level `fn not` owns the name (#1177): see [Fold.has_user_not]. *)
  let user_not = Fold.has_user_not m in
  let run_fn ~changed (fd : Tir.fn_def) =
    { fd with Tir.fn_body = simplify_expr ~user_not ~changed ~pre_perceus fd.Tir.fn_body } in
  Reuse_probe.with_map_facts (fun _ -> [ Reuse_probe.flag user_not ]) @@ fun () ->
  Fn_memo.map_fns (if user_not then settled_user_not else settled) ~changed run_fn m
