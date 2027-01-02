(** The dependency typecheck layer: the part of it that does not need the
    typechecker's own tables.  The capture and install of the layer's state,
    and the staged check itself, are in [Typecheck] ([check_module_core]'s
    [?layer]); the store, the key's driver half and the builder process are in
    [bin/stage_typecheck.ml].  Design: specs/features/typecheck-layer.md. *)
module Ast = March_ast.Ast

(** Where the results of the project's own modules are kept between builds
    ([Typecheck], "The module store"; specs/features/typecheck-module-store.md).
    The driver adds the layer's full key to every key it is given. *)
type module_store = {
  ms_find : string -> string option;
  ms_put : string -> string -> unit;
  ms_note : string -> unit;
  (** What became of each group: "reused M", "checked M: why", "not stored M: why". *)
}

(** What the driver gives a check that may use a dependency layer. *)
type hooks = {
  lh_modules : module_store option;
  (** [Some] to reuse stored results of the project's modules, on top of the
      layer. *)
  lh_is_layer : Ast.decl -> bool;
  (** Is this top-level module one of the dependencies' (not the project's)? *)
  lh_obtain :
    key:string -> build:(unit -> (string, string) result) -> (string, string) result;
  (** The stored layer for [key] (the check's half of the key; the driver
      adds its own), or the result of running [build] in a separate process
      and storing what it returns.  [Error why] when there is none: the check
      then runs whole-program, as if no layer had been asked for. *)
  lh_note : string -> unit;
  (** What became of the layer for this check: "hit", "built", "off: why". *)
}

let real_file f = f <> "" && f <> "<none>" && f <> "<unknown>"

(** The source file a top-level declaration came from: its own span's, or
    for a module whose span carries none (the resolver's wrapper) the first
    one found inside it.  [""] when there is none. *)
let rec decl_file (d : Ast.decl) : string =
  let sp = match d with
    | Ast.DFn (_, sp) | Ast.DLet (_, _, sp) | Ast.DType (_, _, _, _, sp)
    | Ast.DAlwaysLinearType (_, _, _, _, _, sp)
    | Ast.DActor (_, _, _, sp) | Ast.DProtocol (_, _, sp) | Ast.DMod (_, _, _, sp)
    | Ast.DSig (_, _, sp) | Ast.DInterface (_, sp) | Ast.DImpl (_, sp)
    | Ast.DExtern (_, sp) | Ast.DUse (_, sp) | Ast.DAlias (_, sp)
    | Ast.DNeeds (_, sp) | Ast.DProofCap (_, _, sp) | Ast.DTransitions (_, _, sp)
    | Ast.DApp (_, sp) | Ast.DDeriving (_, _, sp) | Ast.DSatisfy (_, _, sp)
    | Ast.DTest (_, sp) | Ast.DDescribe (_, _, sp) | Ast.DSetup (_, sp)
    | Ast.DSetupAll (_, sp) | Ast.DOpts (_, sp) -> sp in
  if real_file sp.Ast.file then sp.Ast.file
  else match d with
    | Ast.DMod (n, _, inner, _) ->
      if real_file n.Ast.span.Ast.file then n.Ast.span.Ast.file
      else
        List.fold_left (fun acc d -> if acc <> "" then acc else decl_file d) "" inner
    | _ -> ""

(** Every binding of [h], oldest first per key, so [tbl_load] rebuilds a
    table with the same lookups (a key bound twice keeps its shadowing). *)
let tbl_dump (h : ('k, 'v) Hashtbl.t) : ('k * 'v) list =
  Hashtbl.fold (fun k v acc -> (k, v) :: acc) h []

let tbl_load (h : ('k, 'v) Hashtbl.t) (l : ('k * 'v) list) : unit =
  Hashtbl.reset h;
  List.iter (fun (k, v) -> Hashtbl.add h k v) l

(** A table as a sorted list: the same bytes under [Marshal] whatever order
    the entries were added in.  For the key only. *)
let tbl_sorted (h : ('k, 'v) Hashtbl.t) : ('k * 'v) list =
  List.sort compare (tbl_dump h)
