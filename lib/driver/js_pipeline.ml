(** Shared TIR compile pipeline: typecheck -> lower -> mono -> ... -> js_emit.

    Mirrors the --target js branch of bin/main.ml's compile_mode handling
    (parse/desugar/stdlib-merge are the caller's responsibility; this
    covers typecheck through js_emit). Used by both the browser live-compile
    entry point (js/march_browser_compile.ml) and its own test suite
    (test/test_codegen.ml). bin/main.ml is NOT changed to call this — see
    the plan's Task 1 note for why. If bin/main.ml's JS pipeline changes,
    update this file to match. *)

let format_diagnostic (d : March_errors.Errors.diagnostic) =
  let open March_errors.Errors in
  let open March_ast.Ast in
  Printf.sprintf "%s:%d:%d: %s" d.span.file d.span.start_line d.span.start_col
    d.message

let compile_module_to_js ~source_file ~fn_lines (m : March_ast.Ast.module_) :
    (string * string option, string list) result =
  let errctx, type_map, _typecheck_env =
    March_typecheck.Typecheck.check_module_full m
  in
  if March_errors.Errors.has_errors errctx then
    let diags = March_errors.Errors.sorted errctx in
    Error
      (List.filter_map
         (fun (d : March_errors.Errors.diagnostic) ->
           match d.March_errors.Errors.severity with
           | March_errors.Errors.Error -> Some (format_diagnostic d)
           | _ -> None)
         diags)
  else
    (* Lemma erasure (reflection design §4.5), then ghost code
       (lib/desugar/ghost.ml), after typechecking: what [bin/main.ml]'s
       [erase_lemmas] does on the native path. *)
    let reserved =
      March_desugar.Lemma_erase.reserved_by
        (List.map fst March_typecheck.Typecheck_builtins.builtin_bindings
         @ List.map fst March_typecheck.Typecheck_builtins.builtin_interface_bindings)
    in
    let erased = March_desugar.Lemma_erase.erase_module ~reserved m.March_ast.Ast.mod_decls in
    match
      March_desugar.Ghost.erase ~reserved ~top:m.March_ast.Ast.mod_name.March_ast.Ast.txt
        ~whole:m.March_ast.Ast.mod_decls erased
    with
    | exception March_desugar.Ghost.Not_erasable (sp, msg) ->
      Error [ Printf.sprintf "%s:%d:%d: error: %s" sp.March_ast.Ast.file sp.March_ast.Ast.start_line
                sp.March_ast.Ast.start_col msg ]
    | decls ->
    let m = { m with March_ast.Ast.mod_decls = decls } in
    let tir = March_tir.Lower.lower_module ~type_map m in
    (* Run-time frames for `restrict` blocks and function `needs` clauses,
       as every other pipeline adds them right after lowering
       (lib/tir/auth_rt.ml). *)
    let tir, restricts_kept =
      March_tir.Auth_rt.restricts tir ~sites:March_tir.Lower.restrict_sites in
    let tir, frames_kept = March_tir.Auth_rt.frames tir ~needs:March_tir.Lower.fn_needs_tbl in
    let tir, grants_kept = March_tir.Auth_rt.grants tir ~tbl:March_tir.Lower.fn_grant_tbl in
    let tir, edges_kept = March_tir.Auth_rt.edges tir in
    let has_frames = frames_kept || restricts_kept || grants_kept || edges_kept in
    let tir = March_tir.Auth_rt.captures tir ~has_frames ~repl:false in
    let iface_methods = March_tir.Lower.get_iface_methods () in
    let tir = March_tir.Mono.monomorphize ~iface_methods tir in
    let tir = March_tir.Fusion.run ~changed:(ref false) tir in
    let policy_violations = March_tir.Policy_dce.audit tir in
    if policy_violations <> [] then
      Error (List.map (fun (_fn, msg) -> msg) policy_violations)
    else
      let tir = March_tir.Defun.defunctionalize tir in
      let tir = March_tir.Join_points.run_pre ~changed:(ref false) tir in
      let tir =
        March_tir.Simplify.run ~pre_perceus:true ~changed:(ref false) tir
      in
      let tir = March_tir.Perceus.perceus tir in
      let tir = March_tir.Escape.escape_analysis tir in
      let tir = March_tir.Opt.run tir in
      let tir_for_js = March_tir.Opt.run tir in
      (try Ok (March_tir.Js_emit.emit_module ~source_file ~fn_lines tir_for_js)
       with March_tir.Js_emit.Js_emit_error msgs -> Error msgs)
