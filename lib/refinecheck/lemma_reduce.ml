(* Proof by normalization of a closed Bool. There is no sampling and no
   assumption about a callee's postcondition. The proof rule does not make
   any new symbol available for unrestricted SMT reflection. *)
module A = March_ast.Ast
module E = March_eval.Eval
module P = March_eval.Eval_prim

let requested fd = List.mem "by_reduction" fd.A.fn_attrs

let valid_shape fd =
  match fd.A.fn_clauses with
  | [{ fc_params = []; fc_guard = None; fc_body = (A.ETuple ([], _) | A.EBlock ([A.ETuple ([], _)], _)); _ }] -> true
  | _ -> false

let allowed name =
  match name with
  | "+" | "-" | "*" | "/" | "%" | "+." | "-." | "*." | "/." | "++" | "==" | "!="
  | "<" | "<=" | ">" | ">=" | "not" | "neg" | "hash" | "is_nil" | "length" | "eq" | "compare"
  | "u8_arr_to_bytes" | "bytes_from_list" | "bytes_to_u8_arr" | "json_parse_fast" | "json_number_string"
  | "json_quote_string" | "json_encode_value" | "html_escape_ctx" | "html_auto_escape"
  | "typed_array_create" | "typed_array_get" | "typed_array_set" | "typed_array_length"
  | "typed_array_slice" | "typed_array_map" | "typed_array_filter" | "typed_array_fold"
  | "typed_array_from_list" | "typed_array_to_list" | "negate" | "byte_to_char"
  | "to_string" | "bool_to_string" | "list_stable_sort_by" | "list_sort_by_int_key"
  | "iolist_hash_fnv1a" | "base64_decode" | "base64_encode" | "stdlib_sha256"
  | "stdlib_base64_decode" | "stdlib_base64_encode" -> true
  | _ ->
    List.exists (fun prefix -> String.starts_with ~prefix name)
      ["<rec:"; "<stub:"; "int_"; "float_"; "math_"; "string_"; "char_"; "simd_";
       "native_int_"; "native_float_"; "native_f32_"; "native_i32_"; "native_u8_"]

let guard name args =
  if not (allowed name) || Witness.blocked_name name then raise (P.Blocked_builtin name);
  (* Allocation inside a primitive doesn't consume interpreter fuel. *)
  match name, args with
  | n, E.VInt count :: _ when (String.ends_with ~suffix:"_make" n || n = "typed_array_create") && count > 65536 ->
    raise (P.Blocked_builtin "allocation limit")
  | ("string_repeat" | "string_pad_left" | "string_pad_right"), E.VString s :: E.VInt n :: _
      when n > 1048576 / max 1 (String.length s) -> raise (P.Blocked_builtin "size limit")
  | _ -> ()

let results = Hashtbl.create 128
(* A counterexample run may have initialized the interpreter before the
   stricter proof guard was installed. Never reuse such an environment.
   Rebuild it once, under the guard, and invalidate the witness cache since
   the interpreter also owns the dispatch tables. *)
let environment = ref (lazy None)
(* Environments built since the process started (tests observe that a
   second pass builds none). *)
let env_builds = ref 0
(* Set by [restart]: the pass's first [prove] still owes the witness what
   building the environment does to it. *)
let owes_invalidation = ref false
let reset (m : A.module_) =
  Hashtbl.clear results;
  owes_invalidation := false;
  environment := lazy (
    incr env_builds;
    Witness.env_state := `Unset;
    E.arm_reduction_budget 100000;
    (* Use the same proof erasure as the driver. For example, List.length
       calls a private induction lemma before entering its actual loop. *)
    let module Erase = March_desugar.Lemma_erase in
    let module B = March_typecheck.Typecheck_builtins in
    let reserved = Erase.reserved_by
        (List.map fst B.builtin_bindings @ List.map fst B.builtin_interface_bindings) in
    let mod_decls = Erase.erase_module ~reserved m.mod_decls in
    try Some (E.eval_module_env { m with mod_decls })
    with P.Blocked_builtin _ | P.Eval_error _ | E.Yield -> None)

let reduce p =
  let saved = !P.reduction_guard in
  P.reduction_guard := Some guard;
  Fun.protect ~finally:(fun () -> P.reduction_guard := saved; E.set_reduction_counting false)
    (fun () ->
      try
        match Lazy.force !environment with
        | None -> Error "unavailable module environment"
        | Some env ->
          E.arm_reduction_budget 100000;
          (match E.eval_expr env p with
           | E.VBool true -> Ok ()
           | E.VBool false -> Error "the theorem reduces to false"
           | _ -> Error "expected a Boolean normal form")
      with
      | E.Yield | Stack_overflow -> Error "reduction limit exceeded"
      | P.Blocked_builtin n -> Error ("unsupported primitive or effect: " ^ n)
      | P.Eval_error msg -> Error msg
      | exn -> Error (Printexc.to_string exn))

(* [reset] again for the module it already holds, as a second pass of one
   check needs it ([Refine_check.check_module], after [Witness.restart]): the
   environment and every verdict are kept.  A verdict is a function of the
   module and the lemma, and the first pass computed it in an environment
   built the same way, so the second pass used to evaluate the whole program
   again only to reduce the same theorems to the same answers.

   What a rebuild did to the witness is kept too: the first [prove] of the
   pass used to build the environment, which made the witness build its own
   again and charge its budget ([Witness.env_state] above).  [prove] now tells
   the witness so without building ([Witness.invalidate]), and the witness
   has the same budget left as before. *)
let restart () = owes_invalidation := Lazy.is_val !environment

let prove fd p =
  if !owes_invalidation then begin
    owes_invalidation := false;
    Witness.invalidate ()
  end;
  let sp = fd.A.fn_name.A.span in
  match Hashtbl.find_opt results sp with
  | Some r -> r
  | None ->
    let r = reduce p in
    Hashtbl.add results sp r;
    r
