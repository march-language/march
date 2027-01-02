(* `--export NAME[=SYMBOL]`: build a shared library that C code can call
   (docs/ffi.md, "Building a C library").

   [requested] reads the flags, [check] finds the functions in the lowered
   program and refuses what C cannot call, and [resolve] hands the emitter
   ([Llvm_shared]) the list, once borrow inference has said which arguments
   each function takes over. *)

open Flags
module Tir = March_tir.Tir

let building () = !c_exports <> []

let fail fmt = Printf.ksprintf (fun m -> Printf.eprintf "march: --export: %s\n%!" m; exit 1) fmt

let is_c_identifier s =
  s <> "" && not (s.[0] >= '0' && s.[0] <= '9')
  && String.for_all (function
      | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) s

(** What the flags ask for: (March name as lowering spells it, C symbol).
    [entry] is the file's module.  Its own functions may be written with or
    without the module name.  The default symbol is the full name with `_` for
    `.`: `Calc_add` for `add` in `mod Calc`. *)
let requested ~(entry : string) : (string * string) list =
  let pairs = List.rev_map (fun flag ->
      let name, symbol = match String.index_opt flag '=' with
        | None -> (flag, None)
        | Some i -> (String.sub flag 0 i,
                     Some (String.sub flag (i + 1) (String.length flag - i - 1))) in
      let prefix = entry ^ "." in
      let pl = String.length prefix in
      let name =
        if String.starts_with ~prefix name then String.sub name pl (String.length name - pl)
        else name in
      let symbol = match symbol with
        | Some s -> s
        | None -> String.map (fun c -> if c = '.' then '_' else c) (prefix ^ name) in
      if name = "" then fail "`%s` names no function" flag;
      if not (is_c_identifier symbol) then
        fail "`%s` is not a C identifier; write --export '%s=some_c_name'" symbol name;
      if String.starts_with ~prefix:"march_" symbol then
        fail "`%s`: names that start with `march_` belong to the runtime; write --export '%s=some_c_name'"
          symbol name;
      (name, symbol)) !c_exports in
  let seen = Hashtbl.create 8 in
  List.iter (fun (_, symbol) ->
      if Hashtbl.mem seen symbol then fail "two functions are exported as `%s`" symbol;
      Hashtbl.replace seen symbol ()) pairs;
  pairs

(** Refuse the modes a library cannot be built in. *)
let check_flags () =
  if building () then begin
    March_tir.Unwind.library := true;
    let no what = fail "cannot be combined with %s" what in
    if not (!do_compile || !emit_llvm) then fail "needs --compile (or --emit-llvm)";
    if !compile_so then no "--compile-so (a hot-reload patch)";
    if !hot_reload_prefix <> None then no "--hot-reload";
    if !do_test then no "--test";
    if !static_build then no "--static";
    if !cap_sandbox then no "--cap-sandbox (the sandbox would apply to the program that loads the library)";
    if String.lowercase_ascii !target_str <> "native" then no ("--target " ^ !target_str);
    if !do_compile && !output_file = "" then
      fail "needs -o with the library's file name, e.g. -o libfoo.so"
  end

let rec shown : Tir.ty -> string = function
  | Tir.TCon (n, []) -> n
  | Tir.TCon (n, args) -> n ^ "(" ^ String.concat ", " (List.map shown args) ^ ")"
  | Tir.TTuple _ -> "a tuple"
  | Tir.TRecord _ -> "a record"
  | Tir.TFn _ -> "a function"
  | Tir.TVar _ -> "a type variable"
  | t -> March_tir.Pp.string_of_ty t

(** The lowered program has each function, and C can pass its arguments and
    read its result. *)
let check (pairs : (string * string) list) (tir : Tir.tir_module) : unit =
  List.iter (fun (name, _) ->
      match List.filter (fun (f : Tir.fn_def) -> f.Tir.fn_name = name) tir.Tir.tm_fns with
      | [] -> fail "there is no function `%s` (a function of another module is written `Module.name`)" name
      | f :: _ ->
        let supported = "a library function's types can be Int, Float, Bool, String and, as the result, ()" in
        List.iter (fun (v : Tir.var) ->
            match v.Tir.v_ty with
            | Tir.TInt | Tir.TFloat | Tir.TBool | Tir.TString -> ()
            | t -> fail "`%s` takes %s, which C cannot pass; %s" name (shown t) supported)
          f.Tir.fn_params;
        (match f.Tir.fn_ret_ty with
         | Tir.TInt | Tir.TFloat | Tir.TBool | Tir.TString -> ()
         | t when March_tir.Llvm_shared.is_unit_ty t -> ()
         | t -> fail "`%s` returns %s, which C cannot read; %s" name (shown t) supported))
    pairs

(** After the pipeline: which String arguments the function borrows, for the
    wrapper to keep the caller's reference to the others. *)
let resolve ~(borrow_map : March_tir.Borrow.borrow_map) (pairs : (string * string) list)
    (tir : Tir.tir_module) : unit =
  let taken = Hashtbl.create 1024 in
  List.iter (fun (f : Tir.fn_def) ->
      Hashtbl.replace taken (March_tir.Llvm_builtins.mangle_extern f.Tir.fn_name) f.Tir.fn_name)
    tir.Tir.tm_fns;
  March_tir.Llvm_toplevel.c_exports := List.map (fun (name, symbol) ->
      (match Hashtbl.find_opt taken symbol with
       | Some f -> fail "the symbol `%s` is already the March function `%s`; write --export '%s=some_other_name'"
                     symbol f name
       | None -> ());
      match List.find_opt (fun (f : Tir.fn_def) -> f.Tir.fn_name = name) tir.Tir.tm_fns with
      | None -> failwith ("--export: the optimiser dropped " ^ name)
      | Some f ->
        { March_tir.Llvm_toplevel.x_fn = name; x_symbol = symbol;
          x_borrowed = List.mapi (fun i _ -> March_tir.Borrow.is_borrowed borrow_map name i)
              f.Tir.fn_params }) pairs
