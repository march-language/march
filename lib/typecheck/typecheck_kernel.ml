(** The initial GPU kernel subset is straight-line Float arithmetic. Reject
    expressions outside the subset before a backend has to interpret them. *)

module Ast = March_ast.Ast
module Err = March_errors.Errors
module Code = March_errors.Code
module Names = Set.Make (String)

type operator = Add | Subtract | Multiply

type scalar =
  | Literal of float
  | Variable of string
  | Binary of operator * scalar * scalar
  | Let of string * scalar * scalar

type t = { parameters : string list; body : scalar }

let annotated (def : Ast.fn_def) = List.mem "kernel" def.fn_attrs

let is_float = function
  | Ast.TyCon ({ txt = "Float"; _ }, []) -> true
  | _ -> false

let explicit_float = Option.fold ~none:false ~some:is_float

let reject span message =
  raise (Err.Diagnostic_exn (Err.make ~code:Code.kernel_subset ~span ("`@[kernel]` " ^ message)))

let rec lower_expr locals = function
  | Ast.ELit (Ast.LitFloat value, _) -> Literal value
  | Ast.EVar name ->
    if not (Names.mem name.txt locals) then
      reject name.span "cannot reference values outside the kernel";
    Variable name.txt
  | Ast.EApp (Ast.EVar { txt = (("+." | "-." | "*.") as op); _ }, [left; right], _) ->
    let op = match op with "+." -> Add | "-." -> Subtract | _ -> Multiply in
    let left = lower_expr locals left in
    Binary (op, left, lower_expr locals right)
  | Ast.EApp (_, _, span) ->
    reject span "supports scalar addition, subtraction and multiplication; calls are forbidden"
  | Ast.EBlock (body, span) -> lower_block locals span body
  | Ast.EAnnot (value, ty, _) when is_float ty -> lower_expr locals value
  | expr ->
    reject (Typecheck_types.span_of_expr expr)
      "supports only straight-line Float scalar expressions and local bindings"

and lower_block locals span = function
  | Ast.ELet ({ bind_pat = Ast.PatVar name; bind_lin = Ast.Unrestricted;
                bind_ty; bind_expr }, _) :: rest when Option.fold ~none:true ~some:is_float bind_ty ->
    let value = lower_expr locals bind_expr in
    Let (name.txt, value, lower_block (Names.add name.txt locals) span rest)
  | [result] -> lower_expr locals result
  | first :: _ ->
    reject (Typecheck_types.span_of_expr first) "expects a local Float binding or a final result"
  | [] -> reject span "requires a final Float result"

let check_attribute (def : Ast.fn_def) =
  if List.exists (String.starts_with ~prefix:"kernel:") def.fn_attrs then
    reject def.fn_name.span "does not take an attribute argument"

(* Both the host checker and shader emitter use this restricted IR. A backend
   never receives an unresolved reference, host call or allocating expression. *)
let lower (def : Ast.fn_def) =
  check_attribute def;
  if not (explicit_float def.fn_ret_ty) then
    reject def.fn_name.span "requires an explicit Float return type";
  if Ast.needs_vars_of_attrs def.fn_attrs <> [] ||
     Option.fold ~none:false ~some:(fun (needs, _) -> needs <> []) def.fn_needs then
    reject def.fn_name.span "cannot declare authority requirements";
  match def.fn_clauses with
  | [{ fc_guard = None; fc_params = ([_] | [_; _] as params); fc_body; _ }] ->
    let locals, parameters = List.fold_left_map (fun locals -> function
      | Ast.FPNamed { param_name; param_ty; param_lin = Ast.Unrestricted }
        when explicit_float param_ty ->
        if Names.mem param_name.txt locals then
          reject param_name.span "requires distinct parameter names";
        Names.add param_name.txt locals, param_name.txt
      | Ast.FPNamed { param_name; _ } | Ast.FPDefault ({ param_name; _ }, _) ->
        reject param_name.span "requires each argument to be a named, unrestricted Float parameter"
      | Ast.FPPat _ ->
        reject def.fn_name.span "requires each argument to be a named, unrestricted Float parameter")
      Names.empty params in
    { parameters; body = lower_expr locals fc_body }
  | _ -> reject def.fn_name.span "requires one unguarded clause with one or two Float parameters"

let check errors def =
  try
    if annotated def then ignore (lower def) else check_attribute def
  with Err.Diagnostic_exn diagnostic -> Err.report errors diagnostic
