(** Module export registry — maps module names to their exported bindings.
    Populated by loading stdlib .march files and by processing DMod declarations.
    Queried by typecheck, eval, and TIR lower when resolving qualified names. *)

(** What kind of export a module member is. *)
type export_kind =
  | ExFn                       (** Function binding *)
  | ExType of int              (** Type constructor with arity *)
  | ExRecord of int * (string * March_ast.Ast.ty) list  (** Record type: arity + field declarations *)
  | ExCtor of string * int     (** Data constructor: parent type name, arity *)
  | ExValue                    (** Top-level let binding *)
  | ExInterface of March_ast.Ast.interface_def  (** Interface definition (for cross-module method resolution) *)

(** A single exported member of a module. *)
type export_entry = {
  ex_name : string;            (** Short name (e.g. "get") *)
  ex_kind : export_kind;
  ex_public : bool;
  ex_fn : March_ast.Ast.fn_def option;
  (** For an [ExFn] read from source: its definition, so the typechecker can
      give a call the function's annotated signature.  [None] otherwise. *)
}

(** All exports from a single module. *)
type module_exports = {
  me_name : string;            (** Module name (e.g. "Map") *)
  me_entries : export_entry list;
}

(** The stdlib file a module name maps to by convention ("HttpClient" ->
    "http_client.march"). *)
val module_name_to_filename : string -> string

(** Register a module's exports in the global registry. *)
val register : string -> module_exports -> unit

(** The types a module body declares at its own level. *)
val declared_type_names : March_ast.Ast.decl list -> string list

(** [qualify_sibling_types ~mod_name ~siblings ty] rewrites each bare
    reference in [ty] to a type in [siblings] as [mod_name.Name], so an
    exported record's field types keep naming the defining module's types
    wherever the record is expanded (#1199). *)
val qualify_sibling_types :
  mod_name:string -> siblings:string list -> March_ast.Ast.ty -> March_ast.Ast.ty

(** Extract the public exports from a list of declarations (a module body).
    Called by the REPL after loading a user module via MARCH_LIB_PATH so the
    module's qualified accesses (`MyMod.foo`) resolve through the registry. *)
val extract_exports : string -> March_ast.Ast.decl list -> module_exports

(** Look up a module's exports by name. *)
val lookup : string -> module_exports option

(** Check whether a module name is known (registered or loadable). *)
val is_known_module : string -> bool

(** Load a stdlib module by name, parse+desugar it, extract public exports,
    and register them. Returns the exports table. Caches results.
    Handles circular dependencies via a "loading" sentinel. *)
val ensure_loaded : string -> module_exports option

(** Set the stdlib directory path for file resolution. *)
val set_stdlib_dir : string -> unit

(** Reset all global state (for testing). *)
val reset : unit -> unit

(** Find the stdlib directory, searching several candidates. *)
val find_stdlib_dir : unit -> string option

(** Find the stdlib .march file path for a module name.  The file must
    declare that module: the CamelCase->snake_case filename guess alone is
    not enough (`Bigint` guesses `bigint.march`, which declares `BigInt`). *)
val find_stdlib_file : string -> string option

(** The module name a stdlib file declares (its first top-level `mod`). *)
val declared_module_of_file : string -> string option

(** The module name of every file in the stdlib directory, in file order: the
    one it declares, else the CamelCase of its filename.  Read from disk once
    per stdlib directory (see [reset]). *)
val stdlib_module_names : unit -> string list
