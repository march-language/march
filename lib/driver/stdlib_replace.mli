(** A user module that takes a stdlib module's place (`config.march` with
    `mod Config`; [March_resolver.Resolver.Replaces]) also gets the calls the
    rest of the stdlib and generated code (`derive`, endpoints) make to that
    module.  Those calls were written for the stdlib's module, and a mismatch
    used to surface as an error inside code the user never wrote, or not at
    all: a type error in a stdlib file is not shown. *)

(** Report into [errors], at the user module's name, each replaced module that
    this program's other code cannot do without:
    - generated code calls it;
    - a stdlib function the program reaches calls a function it does not have;
    - a stdlib function the program reaches calls it and does not typecheck
      ([errors] holds the check's findings).

    [stdlib_decls] is the stdlib without the replaced modules, [user_decls] the
    program's own declarations (imports as [DMod]s), after desugaring.  Costs
    nothing when no module is replaced. *)
val report :
  errors:March_errors.Errors.ctx ->
  stdlib_decls:March_ast.Ast.decl list ->
  user_decls:March_ast.Ast.decl list -> unit
