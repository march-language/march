(** Test-mode declaration collection: DTest/DSetup/DSetupAll/DDescribe →
    TIR test-runner functions (Wave 3 Task 9: split out of [Lower]).

    Moved verbatim from lower.ml's "Test mode" section inside [lower_module].
    That section was originally a set of closures defined INLINE in
    [lower_module], capturing [lower_module]'s own local accumulator refs
    ([fns], [test_pairs]) and its [env]/[m] parameters directly. To move it
    out as a standalone top-level function without duplicating any logic,
    those captures become explicit parameters: [run] below takes the [fns]
    and [test_pairs] refs (so callers see the same accumulation lower.ml's
    orchestrator already performs on them) plus [rename_tir_vars] (from
    [Lower_decls], to match [lower_module]'s `qualify_locals` helper) and
    [with_current_module_fns] (from [Lower_state]). This is a calling-
    convention change only (closure-capture → explicit argument) — every
    expression inside is copied verbatim; no lowering decision changed.

    Includes Wave 3 Task 8's observability comments on the [DMod] case
    (module-alias re-loading for test bodies), which move here unchanged. *)

module Ast = March_ast.Ast

(** Collect and lower every [DTest]/[DSetup]/[DSetupAll]/[DDescribe] block
    reachable from [decls], appending the resulting TIR functions to [fns]
    and (name, display_name) pairs to [test_pairs] — the exact accumulation
    [lower_module] performed when this code lived inline. [env] is the
    top-level lowering env (post Pass-2, i.e. after [lower_mod_decls] has
    already unwound [env.current_module_aliases] back to the entry module's
    own value — see the [DMod] case below for why test bodies must re-load
    per-module aliases from [Lower_state._module_alias_snapshots] rather
    than trusting the live [env]). *)
let run
    (env : Lower_state.env)
    (fns : Tir.fn_def list ref)
    (test_pairs : (string * string) list ref)
    (decls : Ast.decl list)
  : unit =
  let seen : (string * string, int) Hashtbl.t = Hashtbl.create 64 in
  (* Qualify references to module-local fns/lets inside a lowered test or
     setup body.  Test blocks written inside `mod X do ... end` call the
     module's own (often private) helpers UNQUALIFIED, but those helpers
     are emitted as "X.helper" — without the rename the test fn links
     against an undefined bare symbol.  [scopes] has the module's submodules
     and the modules around it too, as for the module's own fns
     ([Lower_decls.lower_mod_decls]). *)
  let qualify_locals scopes fn = Lower_decls.rename_scoped_vars scopes fn in
  (* A test or setup block's name does not say its module, which its
     capabilities are charged to ([Cap_attrib]) and its lets are found by
     ([Module_lets]). *)
  let note_block ~mod_prefix fn_name =
    Hashtbl.replace Lower_state._run_once_fns fn_name ();
    if mod_prefix <> "" then
      Handler_owner.register ~fn_name
        ~owner:(String.sub mod_prefix 0 (String.length mod_prefix - 1)) in
  (* The top-level module a block is in: one test file.  A file's setup blocks
     are for its own tests; of several of one kind the last counts, as in the
     interpreter. *)
  let file_module mod_prefix = match String.index_opt mod_prefix '.' with
    | Some i -> String.sub mod_prefix 0 i
    | None -> "" in
  let tests = ref [] and setups = ref [] and setup_alls = ref [] in
  (* Lower a test-body expression to a zero-arg TIR function. *)
  let lower_test_body test_env ~mod_prefix ~scopes ~test_span display_name body =
    let nth = Option.value ~default:0 (Hashtbl.find_opt seen (mod_prefix, display_name)) in
    Hashtbl.replace seen (mod_prefix, display_name) (nth + 1);
    let fn_name = Tir_names.test_fn_name ~mod_prefix ~display:display_name ~nth in
    let body', locals = Lower_state.with_fn_body (fun () ->
        Lower_match.lower_expr test_env body) in
    Provenance.attach_locals fn_name locals;
    (* First thing the test does: hand the runner its panic header (the
       `test "..."` line under a caret, lib/errors/test_report.ml), which
       march_test_run fills with the message if the body panics. *)
    let body' =
      let header = March_errors.Test_report.panic_header ~span:test_span in
      let hv : Tir.var = {
        v_name = "__test_header";
        v_ty = Tir.TFn ([Tir.TString], Tir.TUnit);
        v_lin = Tir.Unr } in
      Tir.ESeq (Tir.EApp (hv, [Tir.ALit (Ast.LitString header)]), body') in
    let fn : Tir.fn_def = {
      fn_name;
      fn_params = [];
      fn_ret_ty = Tir.TCon ("Unit", []);
      fn_body   = body';
      (* `__march_test_KEY__` runner wrapper: an ordinary zero-arg top-level
         fn from every RC/codegen consumer's perspective (dce.ml's root-set
         detection and llvm_emit's --test driver key off Tir_names.test_fn_name
         directly, not fn_kind), so FnNormal is honest here. *)
      fn_kind   = Tir.FnNormal;
    } in
    let fn = qualify_locals scopes fn in
    note_block ~mod_prefix fn_name;
    tests := (file_module mod_prefix, fn) :: !tests;
    test_pairs := (fn_name, display_name) :: !test_pairs
  in
  (* Recursive collector: descends into DDescribe and DMod blocks.
     [prefix] builds the human-readable display name; [mod_prefix] /
     [scopes] track the enclosing module for symbol renaming.
     [test_env] carries the CURRENT module's [current_module_aliases] —
     re-loaded per [DMod] descent from [_module_alias_snapshots] below,
     since this whole pass runs after [env]'s own module-alias scoping
     (in [lower_mod_decls] above) has already unwound. *)
  let rec collect_tests test_env prefix ~mod_prefix ~scopes decls =
    List.iter (fun d ->
      match d with
      | Ast.DTest (tdef, test_span) ->
        let display = if prefix = "" then tdef.Ast.test_name
                      else prefix ^ " " ^ tdef.Ast.test_name in
        lower_test_body test_env ~mod_prefix ~scopes ~test_span
          display tdef.Ast.test_body
      | Ast.DDescribe (label, inner, _) ->
        let new_prefix = if prefix = "" then label else prefix ^ " " ^ label in
        collect_tests test_env new_prefix ~mod_prefix ~scopes inner
      | Ast.DSetup (body, _) ->
        (* Per-test setup: lower to __march_setup__ (overwritten by last decl) *)
        let body', locals = Lower_state.with_fn_body (fun () ->
            Lower_match.lower_expr test_env body) in
        Provenance.attach_locals Tir_names.setup_fn_name locals;
        let fn : Tir.fn_def = {
          fn_name   = Tir_names.setup_fn_name;
          fn_params = [];
          fn_ret_ty = Tir.TCon ("Unit", []);
          fn_body   = body';
          fn_kind   = Tir.FnNormal;  (* `__march_setup__` — see test-runner comment above *)
        } in
        note_block ~mod_prefix fn.fn_name;
        setups := (file_module mod_prefix, qualify_locals scopes fn) :: !setups
      | Ast.DSetupAll (body, _) ->
        let body', locals = Lower_state.with_fn_body (fun () ->
            Lower_match.lower_expr test_env body) in
        Provenance.attach_locals Tir_names.setup_all_fn_name locals;
        let fn : Tir.fn_def = {
          fn_name   = Tir_names.setup_all_fn_name;
          fn_params = [];
          fn_ret_ty = Tir.TCon ("Unit", []);
          fn_body   = body';
          fn_kind   = Tir.FnNormal;  (* `__march_setup_all__` — see test-runner comment above *)
        } in
        note_block ~mod_prefix fn.fn_name;
        setup_alls := (file_module mod_prefix, qualify_locals scopes fn) :: !setup_alls
      | Ast.DMod (mname, _, inner_decls, _) ->
        let new_mod_prefix = mod_prefix ^ mname.txt ^ "." in
        (* Re-load this module's import aliases (saved during lower_mod_decls)
           so the test bodies inside resolve unqualified names via the module's
           own imports — e.g. `close` → Connection.close, not the global
           Db.close. A fresh [env] value (not a mutation of [test_env]), so
           sibling [DMod]s at this level are unaffected — matching the old
           code's save/restore around [_current_module_aliases] on the
           normal path. NOTE the old dance here was NOT [Fun.protect]-
           guarded (unlike lower_mod_decls'): a throw escaping this
           recursion used to leave the ref dirty, which the env version
           does not reproduce — an UNOBSERVABLE difference (see the
           [env.current_module_aliases] field doc for the full trace:
           no reader outside [lower_module]'s dynamic extent, and the
           next call's entry preamble reset the ref before any read). *)
        let inner_env =
          let base = match Hashtbl.find_opt !Lower_state._module_alias_snapshots new_mod_prefix with
            | Some snap -> { test_env with Lower_state.current_module_aliases = snap }
            | None -> test_env
          in
          (* Also update [mod_prefix] so a colliding-type constructor built
             inside a test/setup body nested in this module gets the same
             collision-conditional qualification [lower_mod_decls]'s normal
             (non-test) path gives it — see [env.mod_prefix]'s field doc
             (Task 3, docs/superpowers/plans/2026-07-21-ctor-module-identity.md). *)
          { base with Lower_state.mod_prefix = new_mod_prefix }
        in
        (* A top-level module from another file (the stdlib, MARCH_LIB_PATH)
           sees no entry fn named like a builtin; in any module, its own fns
           shadow the entry's (see [Lower_state._builtin_shadows]). *)
        let in_file_scope f =
          if mod_prefix = "" then
            Lower_state.with_decl_builtin_shadows d (Lower_decls.decl_span d) f
          else f ()
        in
        let direct_fn_names = Lower_decls.direct_def_names inner_decls in
        let scopes =
          (new_mod_prefix, direct_fn_names @ Lower_decls.nested_qualified_fn_names inner_decls)
          :: scopes in
        in_file_scope (fun () ->
          Lower_state.hiding_builtin_shadows direct_fn_names (fun () ->
            Lower_state.with_current_module_fns direct_fn_names (fun () ->
              collect_tests inner_env prefix ~mod_prefix:new_mod_prefix
                ~scopes inner_decls)))
      | _ -> ()
    ) decls
  in
  collect_tests env "" ~mod_prefix:"" ~scopes:[] decls;
  let files = List.sort_uniq String.compare (List.map fst (!tests @ !setups @ !setup_alls)) in
  if List.length files <= 1 then
    fns := List.map snd !setups @ List.map snd !setup_alls @ List.map snd !tests @ !fns
  else begin
    (* A test binary has one setup function and one setup_all function.  With
       the tests of several files in it, each test calls its own file's setup
       first, and the one setup_all calls each file's. *)
    let rename (kind : string) blocks =
      List.filter_map (fun file ->
          Option.map (fun (fn : Tir.fn_def) ->
              let name = Printf.sprintf "%s$%s" kind file in
              Provenance.rename ~old:fn.fn_name ~new_:name;
              Hashtbl.replace Lower_state._run_once_fns name ();
              if file <> "" then Handler_owner.register ~fn_name:name ~owner:file;
              (file, { fn with fn_name = name }))
            (List.assoc_opt file blocks)) files in
    let call (fn : Tir.fn_def) =
      Tir.EApp ({ Tir.v_name = fn.fn_name; v_ty = Tir.TFn ([], fn.fn_ret_ty); v_lin = Tir.Unr }, []) in
    let setups = rename Tir_names.setup_fn_name !setups in
    let setup_alls = rename Tir_names.setup_all_fn_name !setup_alls in
    let tests = List.map (fun (file, (fn : Tir.fn_def)) ->
        match List.assoc_opt file setups with
        | None -> fn
        | Some setup ->
          (* After the header, so a panic in the setup is this test's. *)
          (match fn.fn_body with
           | Tir.ESeq (header, body) ->
             { fn with fn_body = Tir.ESeq (header, Tir.ESeq (call setup, body)) }
           | body -> { fn with fn_body = Tir.ESeq (call setup, body) })) !tests in
    let setup_all = match List.rev_map (fun (_, fn) -> call fn) setup_alls with
      | [] -> []
      | last :: before ->
        [ { Tir.fn_name = Tir_names.setup_all_fn_name; fn_params = [];
            fn_ret_ty = Tir.TCon ("Unit", []);
            fn_body = List.fold_left (fun rest e -> Tir.ESeq (e, rest)) last before;
            fn_kind = Tir.FnNormal } ] in
    fns := setup_all @ List.map snd setups @ List.map snd setup_alls @ tests @ !fns
  end
