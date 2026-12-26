(** The compile-time check of a Datalog rule text: what a [~dl"..."] literal
    must pass before the program is built.

    The engine is March code (stdlib/datalog.march) and runs later, when the
    program does.  This module repeats the engine's static stage in the
    compiler: the text syntax, one width per relation, variable safety, the
    lattice declarations and stratification.  [engine_error] gives the verdict
    in the engine's own words, and test/test_dl_check.ml holds the two equal
    on a corpus, so a literal that passes here cannot fail in
    [Datalog.of_string_exn] at run time.

    On top of that, [check] reads the literal against a schema: the relations
    the surrounding program declares with [derive Relation]. *)

(** The kind of a column: a symbol ([String]) or an integer ([Int]). *)
type col_ty = Sym | Int

(** A declared relation: the record type it comes from and its columns in
    order, each with its field name. *)
type relation = { rel_type : string; rel_cols : (string * col_ty) list }

(** One finding.  [off] and [len] are a byte range of the rule text ([len] is
    0 at the end of the text); [line] and [col] are the same start, 1-based. *)
type problem = {
  off : int;
  len : int;
  line : int;
  col : int;
  msg : string;
  note : string option;
}

(** The engine's verdict on [text], as [Datalog.error_to_string] words it:
    [None] when [Datalog.of_string] accepts it. *)
val engine_error : string -> string option

(** Check [text].  [schema name] is the declared relation of that name, if
    any; [known] lists every declared relation's name, for spelling hints.
    The result is empty when the literal is accepted.  A text the engine
    refuses gives that one problem; otherwise every schema problem is listed,
    in text order:
    - a relation read in a rule body that no rule defines and the schema does
      not declare;
    - a declared relation used with the wrong number of columns;
    - a constant or variable used at two different kinds. *)
val check : schema:(string -> relation option) -> known:string list -> string -> problem list
