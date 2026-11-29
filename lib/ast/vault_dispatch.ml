(** A named Vault uses the element type at its use site, which is available
    only after inference. Keeping the rewrite here gives the interpreter and
    lowering the same trusted stamp and leaves the source API unchanged. *)

type operation = Open | Whereis | Set | Get

let operation = function
  | "Vault.new" | "Vault.open" -> Some Open
  | "Vault.whereis" -> Some Whereis
  | "Vault.ns_set" -> Some Set
  | "Vault.ns_get" -> Some Get
  | _ -> None

let stamp : (string -> Ast.expr list -> Ast.span -> (operation * string) option) ref =
  ref (fun _ _ _ -> None)

let resolve name args sp =
  match !stamp name args sp with
    | Some (op, stamp) ->
       let target, arity = match op with
         | Open -> "Vault.typed_open", 1
         | Whereis -> "Vault.typed_whereis", 1
         | Set -> "Vault.typed_ns_set", 3
         | Get -> "Vault.typed_ns_get", 2
       in
       if List.length args = arity then Some (target, stamp) else None
    | None -> None

let rewrite = function
  | Ast.EApp (Ast.EVar name, args, sp) ->
    (match resolve name.txt args sp with
    | Some (target, stamp) ->
       let stamp_span = { sp with file = "<vault-type>" } in
       Some (Ast.EApp
         (Ast.EVar { txt = target; span = stamp_span },
          args @ [Ast.ELit (Ast.LitString stamp, stamp_span)], sp))
     | None -> None)
  | _ -> None
