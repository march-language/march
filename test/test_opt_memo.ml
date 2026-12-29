(** The optimiser's memory between rounds ([Fn_memo]) and the one-walk DCE.

    Both are meant to change no output.  [scripts/ir-oracle.sh] shows it on
    real programs; these cases show it on random TIR built to be awkward:
    four variable names for every binder, so nearly every one shadows
    another, and functions that call each other, mutually too.

    The [Reference] functions are the algorithms the current ones replaced,
    kept here as the definition of the right answer. *)

open March_tir
module SS = Dce.StringSet

(* ── Random TIR ────────────────────────────────────────────────────────── *)

let v name ty : Tir.var = { v_name = name; v_ty = ty; v_lin = Tir.Unr }
let fn_names = [| "main"; "f"; "M.g"; "M.h$Int"; "M.h"; "k"; "x" |]
let vars = [| "x"; "y"; "z"; "w" |]
let int_lit n = Tir.ALit (March_ast.Ast.LitInt n)

let pick st a = a.(Random.State.int st (Array.length a))

let atom st =
  match Random.State.int st 6 with
  | 0 -> int_lit (Random.State.int st 3)
  | 1 -> Tir.ALit (March_ast.Ast.LitBool (Random.State.bool st))
  | 2 -> Tir.ADefRef { Tir.did_name = pick st fn_names; did_hash = "" }
  | _ -> Tir.AVar (v (pick st vars) Tir.TInt)

let var_atom st = Tir.AVar (v (pick st vars) Tir.TInt)

let leaf st : Tir.expr =
  match Random.State.int st 16 with
  | 0 -> Tir.ETuple [ atom st; atom st ]
  | 1 -> Tir.ERecord [ ("a", atom st); ("b", atom st) ]
  | 2 -> Tir.EField (var_atom st, "a")
  | 3 -> Tir.EUpdate (var_atom st, [ ("a", atom st) ])
  | 4 -> Tir.EIncRC (var_atom st)
  | 5 | 6 -> Tir.EDecRC (var_atom st)
  | 7 -> Tir.EFree (var_atom st)
  | 8 -> Tir.ECallPtr (var_atom st, [ atom st ])
  | 9 -> Tir.EAlloc (Tir.TCon (Tir_names.clo_struct_name ~fn_name:"f" ~lam_uid:"1", []),
                     [ Tir.AVar (v (pick st fn_names) Tir.TInt); atom st ])
  | 10 | 11 | 12 ->
    let f = pick st fn_names in
    (* Arity 1 everywhere, now and then the wrong one. *)
    Tir.EApp (v f Tir.TInt,
              if Random.State.int st 8 = 0 then [] else [ atom st ])
  | 13 -> Tir.EApp (v (pick st [| "+"; "*"; "=="; "print_int"; "&&" |]) Tir.TInt, [ atom st; atom st ])
  | _ -> Tir.EAtom (atom st)

let rec expr st depth : Tir.expr =
  if depth = 0 then leaf st
  else
    let e () = expr st (depth - 1) in
    match Random.State.int st 10 with
    | 0 | 1 | 2 | 3 | 4 ->
      let rhs = if Random.State.int st 4 = 0 then e () else leaf st in
      Tir.ELet (v (pick st vars) Tir.TInt, rhs, e ())
    | 5 | 6 -> Tir.ESeq (leaf st, e ())
    | 7 | 8 ->
      let br () : Tir.branch =
        { br_tag = pick st [| "A"; "B" |];
          br_vars = List.init (Random.State.int st 3) (fun _ -> v (pick st vars) Tir.TInt);
          br_body = e () } in
      Tir.ECase (atom st, [ br (); br () ], if Random.State.bool st then Some (e ()) else None)
    | _ ->
      if Random.State.int st 3 > 0 then leaf st
      else
        Tir.ELetRec
          ([ { Tir.fn_name = pick st vars; fn_params = [ v (pick st vars) Tir.TInt ];
               fn_ret_ty = Tir.TInt; fn_body = e (); fn_kind = Tir.FnNormal } ],
           e ())

let module_ st : Tir.tir_module =
  let fns =
    Array.to_list fn_names
    |> List.filter (fun n -> n = "main" || Random.State.int st 5 > 0)
    |> List.map (fun n : Tir.fn_def ->
        { fn_name = n; fn_params = [ v (pick st vars) Tir.TInt ]; fn_ret_ty = Tir.TInt;
          fn_body = expr st (1 + Random.State.int st 6); fn_kind = Tir.FnNormal }) in
  { tm_name = "T"; tm_fns = fns; tm_types = []; tm_externs = [];
    tm_exports = []; tm_tests = []; tm_io_fns = [] }

let show (m : Tir.tir_module) =
  String.concat "\n" (List.map Pp.string_of_fn_def m.Tir.tm_fns)

(* ── The replaced algorithms ───────────────────────────────────────────── *)

module Reference = struct
  let rec dce_expr ~impure_fns ~changed : Tir.expr -> Tir.expr = function
    | Tir.ELet (v, rhs, body) ->
      let rhs' = dce_expr ~impure_fns ~changed rhs in
      let body' = dce_expr ~impure_fns ~changed body in
      let used = SS.mem v.Tir.v_name (Dce.free_vars body') in
      let only_self_released () =
        Dce.scalar_aggregate_literal rhs'
        && not (SS.mem v.Tir.v_name (Dce.free_vars (Dce.strip_own_release v.Tir.v_name body'))) in
      if used && only_self_released () then begin
        changed := true; Dce.strip_own_release v.Tir.v_name body'
      end
      else if used then Tir.ELet (v, rhs', body')
      else if Purity.is_pure_ext impure_fns rhs' then (changed := true; body')
      else (changed := true; Tir.ESeq (rhs', body'))
    | Tir.ECase (a, branches, default) ->
      Tir.ECase (a,
        List.map (fun b ->
            { b with Tir.br_body = dce_expr ~impure_fns ~changed b.Tir.br_body }) branches,
        Option.map (dce_expr ~impure_fns ~changed) default)
    | Tir.ELetRec (fns, body) ->
      Tir.ELetRec
        (List.map (fun fd ->
             { fd with Tir.fn_body = dce_expr ~impure_fns ~changed fd.Tir.fn_body }) fns,
         dce_expr ~impure_fns ~changed body)
    | Tir.ESeq (e1, e2) ->
      Tir.ESeq (dce_expr ~impure_fns ~changed e1, dce_expr ~impure_fns ~changed e2)
    | other -> other

  let impure_fns (m : Tir.tir_module) =
    let rec fix impure =
      let impure' =
        List.fold_left (fun acc (fd : Tir.fn_def) ->
            if Purity.is_pure_ext acc fd.fn_body then acc else SS.add fd.fn_name acc)
          impure m.tm_fns in
      if SS.cardinal impure' = SS.cardinal impure then impure else fix impure' in
    fix SS.empty

  let reachable (m : Tir.tir_module) =
    let names = SS.of_list (List.map (fun (fd : Tir.fn_def) -> fd.fn_name) m.tm_fns) in
    let refs n =
      List.fold_left (fun s (fd : Tir.fn_def) ->
          if fd.fn_name = n then SS.union s (SS.inter names (Dce.free_vars fd.fn_body)) else s)
        SS.empty m.tm_fns in
    let rec go seen = function
      | [] -> seen
      | n :: rest when SS.mem n seen -> go seen rest
      | n :: rest -> go (SS.add n seen) (SS.elements (refs n) @ rest) in
    go SS.empty (Dce.root_names m)

  let dce (m : Tir.tir_module) =
    let impure_fns = impure_fns m and changed = ref false in
    let fns = List.map (fun (fd : Tir.fn_def) ->
        { fd with fn_body = dce_expr ~impure_fns ~changed fd.fn_body }) m.tm_fns in
    let m1 = { m with tm_fns = fns } in
    let keep = reachable m1 in
    let kept = List.filter (fun (fd : Tir.fn_def) -> SS.mem fd.fn_name keep) fns in
    if List.compare_lengths kept fns < 0 then changed := true;
    ({ m1 with tm_fns = kept }, !changed)
end

(* ── Cases ─────────────────────────────────────────────────────────────── *)

let rounds = 2500

let each_random f =
  for seed = 1 to rounds do
    f seed (Random.State.make [| seed |])
  done

let test_note_free () =
  let with_binder = ref 0 in
  each_random (fun seed st ->
      let e = expr st 6 in
      let tbl = Hashtbl.create 8 in
      Dce.note_free tbl e;
      let got = Hashtbl.fold (fun n () s -> SS.add n s) tbl SS.empty in
      if not (SS.equal got (Dce.free_vars e)) then
        Alcotest.failf "seed %d: free names differ on\n%s" seed (Pp.string_of_expr e);
      (match e with Tir.ELet _ -> incr with_binder | _ -> ()));
  Alcotest.(check bool) "the corpus has binders" true (!with_binder > rounds / 10)

let test_impure_fns () =
  each_random (fun seed st ->
      let m = module_ st in
      if not (SS.equal
                (SS.of_list (Purity.StringSet.elements (Purity.impure_fns_of_module m)))
                (Reference.impure_fns m))
      then Alcotest.failf "seed %d: impure functions differ on\n%s" seed (show m))

let test_dce () =
  let removed = ref 0 and untouched = ref 0 in
  each_random (fun seed st ->
      let m = module_ st in
      let want, want_changed = Reference.dce m in
      let changed = ref false in
      let got = Dce.run ~changed m in
      if got <> want || !changed <> want_changed then
        Alcotest.failf "seed %d: DCE differs on\n%s\n-- got\n%s\n-- want\n%s" seed
          (show m) (show got) (show want);
      List.iter (fun (fd : Tir.fn_def) ->
          if List.memq fd got.tm_fns then incr untouched else incr removed) m.tm_fns);
  Alcotest.(check bool) "both outcomes occur" true (!removed > 100 && !untouched > 100)

(* The right-hand side becomes a scalar literal only once its own dead binding
   is gone; the literal is then dead but for its release. *)
let test_dce_literal_after_shrinking () =
  let w = v "w" (Tir.TRecord [ ("a", Tir.TInt) ]) and dead = v "dead" Tir.TInt in
  let body =
    Tir.ELet (w, Tir.ELet (dead, Tir.EAtom (int_lit 1), Tir.ERecord [ ("a", int_lit 2) ]),
              Tir.ESeq (Tir.EDecRC (Tir.AVar w), Tir.EAtom (int_lit 3))) in
  let changed = ref false in
  let got = Dce.dce_into (Hashtbl.create 8) ~impure_fns:(lazy SS.empty) ~changed body in
  Alcotest.(check string) "the record and its release are gone"
    (Pp.string_of_expr (Tir.EAtom (int_lit 3))) (Pp.string_of_expr got)

let without_memo f =
  Fn_memo.disabled := true;
  Fun.protect f ~finally:(fun () -> Fn_memo.disabled := false)

let with_local_counters f =
  let was = !Tir_names.fn_local_counters in
  Tir_names.fn_local_counters := true;
  Fun.protect f ~finally:(fun () -> Tir_names.fn_local_counters := was)

let test_opt_random () =
  let rounds_run = Array.make 6 0 in
  with_local_counters (fun () ->
      each_random (fun seed st ->
          let m = module_ st in
          let got = Opt.run m in
          let n = !Opt.last_iterations and conv = !Opt.last_converged in
          let want = without_memo (fun () -> Opt.run m) in
          rounds_run.(n) <- rounds_run.(n) + 1;
          if got <> want || n <> !Opt.last_iterations || conv <> !Opt.last_converged then
            Alcotest.failf "seed %d: the optimiser's memory changed its result on\n%s\n-- got\n%s\n-- want\n%s"
              seed (show m) (show got) (show want)));
  Alcotest.(check bool) "several modules need three rounds or more" true
    (rounds_run.(3) + rounds_run.(4) + rounds_run.(5) > 100)

(* A function whose body keeps its name but not its value must be seen again;
   one pass's record must not outlive the run. *)
let test_memo_identity () =
  let t : int Fn_memo.t = Fn_memo.create () in
  let calls = ref 0 in
  let size (fd : Tir.fn_def) = incr calls; Inline.node_count fd.fn_body in
  let fd n : Tir.fn_def =
    { fn_name = "f"; fn_params = []; fn_ret_ty = Tir.TInt; fn_kind = Tir.FnNormal;
      fn_body = Tir.ETuple (List.init n (fun i -> int_lit i)) } in
  let a = fd 1 and b = Tir.{ (fd 1) with fn_body = ESeq (EAtom (int_lit 1), EAtom (int_lit 2)) } in
  Fn_memo.scope (fun () ->
      let ga = Fn_memo.get t size a in
      ignore (Fn_memo.get t size a);
      Alcotest.(check int) "same value: asked once" 1 !calls;
      Alcotest.(check bool) "same name, other body: computed again" true
        (Fn_memo.get t size b <> ga);
      Alcotest.(check int) "asked again" 2 !calls);
  Alcotest.(check int) "nothing kept after the run" 0 (Hashtbl.length t);
  ignore (Fn_memo.get t size a);
  Alcotest.(check int) "nothing kept outside a run" 0 (Hashtbl.length t)

(* DCE can drop the module's own [not] between rounds, which allows folds
   that were forbidden before. *)
let test_user_not_dropped () =
  let call f args = Tir.EApp (v f Tir.TBool, args) in
  let fn name params body : Tir.fn_def =
    { fn_name = name; fn_params = params; fn_ret_ty = Tir.TBool; fn_body = body;
      fn_kind = Tir.FnNormal } in
  let x = v "x" Tir.TBool in
  let m = { (module_ (Random.State.make [| 1 |])) with
            Tir.tm_fns =
              [ fn "main" [ x ] (call "==" [ Tir.AVar x; Tir.ALit (March_ast.Ast.LitBool false) ]);
                fn "not" [ x ] (Tir.EAtom (Tir.AVar x)) ] } in
  let got = Opt.run m in
  Alcotest.(check string) "as without the memory"
    (show (without_memo (fun () -> Opt.run m))) (show got);
  match (List.hd got.Tir.tm_fns).Tir.fn_body with
  | Tir.EApp ({ v_name = "not"; _ }, _) -> ()
  | e -> Alcotest.failf "the fold did not happen once `not` was gone: %s" (Pp.string_of_expr e)

let suites =
  [ ("opt-memo",
     [ Alcotest.test_case "free names: one walk agrees with free_vars" `Quick test_note_free;
       Alcotest.test_case "impure functions agree with the fixpoint" `Quick test_impure_fns;
       Alcotest.test_case "DCE agrees with the per-let algorithm" `Quick test_dce;
       Alcotest.test_case "DCE: a literal left by the DCE of its own binding" `Quick test_dce_literal_after_shrinking;
       Alcotest.test_case "Opt.run: same module with and without the memory" `Quick test_opt_random;
       Alcotest.test_case "an entry holds for one function value only" `Quick test_memo_identity;
       Alcotest.test_case "folds allowed once a user `not` is dropped" `Quick test_user_not_dropped ]) ]
