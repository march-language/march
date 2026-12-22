open March_ast.Ast
module Err = March_errors.Errors
module Resolver = March_resolver.Resolver

(* Every variable name in [e]. *)
let names_in (e : expr) : name list =
  let acc = ref [] in
  ignore (March_ast.Calls.exists_subexpr
            (function EVar n -> acc := n :: !acc; false | _ -> false) e);
  !acc

let fn_exprs (def : fn_def) =
  List.concat_map (fun (c : fn_clause) ->
      Option.to_list c.fc_guard @ [ c.fc_body ]
      @ List.filter_map (function FPDefault (_, e) -> Some e | _ -> None) c.fc_params)
    def.fn_clauses

let rec decl_exprs (d : decl) : expr list =
  match d with
  | DFn (def, _) -> fn_exprs def
  | DLet (_, b, _) -> [ b.bind_expr ]
  | DImpl (idef, _) -> List.concat_map (fun (_, def) -> fn_exprs def) idef.impl_methods
  | DInterface (idef, _) ->
    List.filter_map (fun (m : method_decl) -> m.md_default) idef.iface_methods
  | DActor (_, _, a, _) ->
    a.actor_init :: List.map (fun (h : actor_handler) -> h.ah_body)
      (a.actor_handlers @ Option.to_list a.actor_on_stop)
    @ List.map snd (Option.to_list a.actor_migrate)
  | DTest (t, _) -> [ t.test_body ]
  | DSetup (e, _) | DSetupAll (e, _) -> [ e ]
  | DApp (a, _) -> a.app_body :: Option.to_list a.app_on_start @ Option.to_list a.app_on_stop
  | DMod (_, _, ds, _) | DDescribe (_, ds, _) -> List.concat_map decl_exprs ds
  | _ -> []

let join p s = if p = "" then s else p ^ "." ^ s

(* The names [ds] defines, qualified from [prefix]. *)
let rec defined prefix (ds : decl list) : string list =
  List.concat_map (function
      | DFn (def, _) -> [ join prefix def.fn_name.txt ]
      | DLet (_, b, _) -> List.map (join prefix) (March_ast.Calls.pattern_vars [] b.bind_pat)
      | DExtern (e, _) ->
        List.map (fun (f : extern_fn) -> join prefix f.ef_name.txt) e.ext_fns
      | DInterface (i, _) ->
        List.map (fun (m : method_decl) -> join prefix m.md_name.txt) i.iface_methods
      | DMod (n, _, inner, _) -> defined (join prefix n.txt) inner
      | _ -> []) ds

let within (sp : span) (outer : span) =
  sp.file = outer.file
  && (sp.start_line, sp.start_col) >= (outer.start_line, outer.start_col)
  && (sp.end_line, sp.end_col) <= (outer.end_line, outer.end_col)

let report ~errors ~stdlib_decls ~user_decls =
  let replaced = List.filter_map (function
      | DMod (n, _, ds, _) ->
        (match Resolver.stdlib_replacement n n.span.file with
         | Resolver.Replaces _ -> Some (n, defined n.txt ds)
         | Resolver.Unrelated | Resolver.Reserved _ -> None)
      | _ -> None) user_decls in
  if replaced <> [] then begin
    (* The replaced module a name is in. *)
    let target (q : string) =
      List.find_opt (fun ((n : name), _) -> String.starts_with ~prefix:(n.txt ^ ".") q) replaced in
    let reported = Hashtbl.create 4 in
    let refuse (n : name) why =
      if not (Hashtbl.mem reported n.txt) then begin
        Hashtbl.replace reported n.txt ();
        let std = match March_modules.Module_registry.find_stdlib_file n.txt with
          | Some p -> Resolver.stdlib_display p
          | None -> "stdlib" in
        Err.report errors
          (Err.make ~code:March_errors.Code.stdlib_module_reserved ~span:n.span
             ~notes:[ "hint: rename your module; the standard library's then stays" ]
             (Printf.sprintf
                "`%s` declares `mod %s`, which cannot take the place of the standard library's \
                 (`%s`) in this program: %s." n.span.file n.txt std why))
      end in
    (* Generated code carries no source file. *)
    let generated (sp : span) = sp.file = dummy_span.file || sp.file = "" in
    let user_names = List.concat_map names_in (List.concat_map decl_exprs user_decls) in
    List.iter (fun (n : name) ->
        match target n.txt with
        | Some (m, _) when generated n.span ->
          refuse m (Printf.sprintf "code generated for it (by a `derive`, for one) calls `%s`" n.txt)
        | _ -> ()) user_names;
    (* The refusal says what is wrong; errors inside the generated code only
       repeat it. *)
    if Hashtbl.length reported > 0 then
      errors.Err.diagnostics <-
        List.filter (fun (d : Err.diagnostic) ->
            not (d.severity = Err.Error && generated d.span)) errors.Err.diagnostics;
    (* The stdlib functions the program reaches. A module's impls count as
       reached with any function of it. *)
    let fns : (string, span * string list) Hashtbl.t = Hashtbl.create 4096 in
    let impls : (string, string list) Hashtbl.t = Hashtbl.create 64 in
    let rec index prefix ds =
      List.iter (fun d ->
          let names () = List.map (fun (n : name) -> n.txt) (List.concat_map names_in (decl_exprs d)) in
          match d with
          | DFn (def, sp) ->
            let q = join prefix def.fn_name.txt in
            let prev = match Hashtbl.find_opt fns q with Some (_, ns) -> ns | None -> [] in
            Hashtbl.replace fns q (sp, names () @ prev)
          | DLet (_, b, sp) ->
            List.iter (fun v -> Hashtbl.replace fns (join prefix v) (sp, names ()))
              (March_ast.Calls.pattern_vars [] b.bind_pat)
          | DImpl _ | DActor _ ->
            Hashtbl.replace impls prefix
              (names () @ Option.value ~default:[] (Hashtbl.find_opt impls prefix))
          | DMod (n, _, inner, _) -> index (join prefix n.txt) inner
          | _ -> ()) ds in
    index "" stdlib_decls;
    let seen = Hashtbl.create 256 in
    let queue = Queue.create () in
    let module_of q = match String.rindex_opt q '.' with
      | Some i -> String.sub q 0 i | None -> "" in
    let reach ~from q =
      (* A bare name inside a module is that module's own function first. *)
      let q = let local = join from q in if Hashtbl.mem fns local then local else q in
      if Hashtbl.mem fns q && not (Hashtbl.mem seen q) then begin
        Hashtbl.replace seen q (); Queue.add q queue
      end in
    List.iter (fun (n : name) -> reach ~from:"" n.txt) user_names;
    let bad = ref [] in
    let visit ~from ~caller ~span names =
      List.iter (fun q ->
          match target q with
          | Some (m, defs) ->
            if not (List.mem q defs) then
              refuse m (Printf.sprintf "it has no `%s`, which the standard library's `%s` calls"
                          (String.sub q (String.length m.txt + 1)
                             (String.length q - String.length m.txt - 1)) caller)
            else Option.iter (fun sp -> bad := (m, q, caller, sp) :: !bad) span
          | None -> reach ~from q) names in
    while not (Queue.is_empty queue) do
      let q = Queue.take queue in
      let sp, names = Hashtbl.find fns q in
      let from = module_of q in
      visit ~from ~caller:q ~span:(Some sp) names;
      match Hashtbl.find_opt impls from with
      | Some names when from <> "" ->
        Hashtbl.remove impls from;
        visit ~from ~caller:from ~span:None names
      | _ -> ()
    done;
    let found = Err.sorted errors in
    List.iter (fun (m, q, caller, sp) ->
        if List.exists (fun (d : Err.diagnostic) ->
            d.severity = Err.Error && within d.span sp) found
        then
          refuse m (Printf.sprintf
                      "its `%s` does not have the type the standard library's `%s` calls it with"
                      (String.sub q (String.length m.txt + 1)
                         (String.length q - String.length m.txt - 1)) caller)) !bad
  end
