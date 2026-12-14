(** The initial GPU kernel subset is straight-line Float arithmetic. Reject
    expressions outside the subset before a backend has to interpret them. *)

module Ast = March_ast.Ast
module Err = March_errors.Errors
module Code = March_errors.Code
module Names = Set.Make (String)

let is_float = function
  | Ast.TyCon ({ txt = "Float"; _ }, []) -> true
  | _ -> false

let explicit_float = Option.fold ~none:false ~some:is_float

let error errors span message =
  Err.error errors ~code:Code.kernel_subset ~span ("`@[kernel]` " ^ message)

let rec check_expr errors locals = function
  | Ast.ELit (Ast.LitFloat _, _) -> ()
  | Ast.EVar name ->
    if not (Names.mem name.txt locals) then
      error errors name.span "cannot reference values outside the kernel"
  | Ast.EApp (Ast.EVar { txt = ("+." | "-." | "*."); _ }, [left; right], _) ->
    check_expr errors locals left;
    check_expr errors locals right
  | Ast.EApp (_, _, span) ->
    error errors span "supports scalar addition, subtraction and multiplication; calls are forbidden"
  | Ast.EBlock (body, _) -> check_block errors locals body
  | Ast.EAnnot (value, ty, _) when is_float ty -> check_expr errors locals value
  | expr ->
    error errors (Typecheck_types.span_of_expr expr)
      "supports only straight-line Float scalar expressions and local bindings"

and check_block errors locals = function
  | Ast.ELet ({ bind_pat = Ast.PatVar name; bind_lin = Ast.Unrestricted;
                bind_ty; bind_expr }, _) :: rest when Option.fold ~none:true ~some:is_float bind_ty ->
    check_expr errors locals bind_expr;
    check_block errors (Names.add name.txt locals) rest
  | [result] -> check_expr errors locals result
  | first :: _ ->
    error errors (Typecheck_types.span_of_expr first) "expects a local Float binding or a final result"
  | [] -> ()

let check errors (def : Ast.fn_def) =
  if List.exists (String.starts_with ~prefix:"kernel:") def.fn_attrs then
    error errors def.fn_name.span "does not take an attribute argument";
  if List.mem "kernel" def.fn_attrs then begin
    if not (explicit_float def.fn_ret_ty) then
      error errors def.fn_name.span "requires an explicit Float return type";
    if Ast.needs_vars_of_attrs def.fn_attrs <> [] ||
       Option.fold ~none:false ~some:(fun (needs, _) -> needs <> []) def.fn_needs then
      error errors def.fn_name.span "cannot declare authority requirements";
    match def.fn_clauses with
    | [{ fc_guard = None; fc_params = (_ :: _ as params); fc_body; _ }]
      when List.length params <= 2 ->
      let locals = List.fold_left (fun locals -> function
        | Ast.FPNamed { param_name; param_ty; param_lin = Ast.Unrestricted }
          when explicit_float param_ty -> Names.add param_name.txt locals
        | Ast.FPNamed { param_name; _ } | Ast.FPDefault ({ param_name; _ }, _) ->
          error errors param_name.span "requires each argument to be a named, unrestricted Float parameter";
          locals
        | Ast.FPPat _ ->
          error errors def.fn_name.span "requires each argument to be a named, unrestricted Float parameter";
          locals) Names.empty params in
      check_expr errors locals fc_body
    | _ -> error errors def.fn_name.span "requires one unguarded clause with one or two Float parameters"
  end
