(** A small Datalog engine.

    Stratified negation, comparison filters, semi-naive bottom-up evaluation
    and derivation provenance.  A program that passes {!compile} always
    terminates, and its result does not depend on the order of rules or facts.

    Not here yet: lattice columns, incremental add/retract, solver constraints. *)

type const = Sym of string | Int of int
type term = Var of string | Const of const
type atom = { pred : string; args : term list }
type cmp = Eq | Ne | Lt | Le | Gt | Ge

type literal =
  | Pos of atom
  | Neg of atom  (** A variable whose name starts with [_] is existential here. *)
  | Cmp of cmp * term * term

type rule = { label : string; head : atom; body : literal list }
(** A rule with an empty body and a ground head is a fact. *)

type fact = string * const list

type error =
  | Arity_mismatch of { pred : string; expected : int; got : int }
  | Unsafe_variable of { rule : string; var : string }
      (** A head, negated or compared variable that no positive atom binds. *)
  | Unstratified of { pred : string }
      (** [pred] depends on its own negation. *)
  | Parse_error of { line : int; msg : string }

val string_of_error : error -> string

(** {1 Programs} *)

type program

val compile : rule list -> (program, error) result
(** Check arities, safety and stratification. *)

val parse : string -> (rule list, error) result
(** Text syntax:
    {v
    % comment
    depends(app, "http-client").
    reaches(X, Y) :- depends(X, Y).
    [step] reaches(X, Z) :- depends(X, Y), reaches(Y, Z).
    leaf(X) :- node(X), not depends(X, _).
    big(X) :- size(X, N), N >= 100.
    v}
    Variables start with an upper-case letter or [_]; a bare [_] is a fresh
    variable.  [[name]] labels a rule for provenance; the default label is
    [pred#k], the k-th rule for that head. *)

val of_string : string -> (program, error) result
(** [parse] then [compile]. *)

(** {1 Evaluation} *)

type provenance =
  | Off
  | First  (** One derivation per fact: enough for {!explain}. *)
  | All  (** Every rule instance that derives each fact. *)

type db

val run : ?provenance:provenance -> program -> fact list -> (db, error) result
(** Evaluate to the fixpoint over the program's own facts plus the given ones.
    [provenance] defaults to [First]. *)

val facts : db -> string -> const list list
(** All tuples of a relation, sorted. *)

val mem : db -> fact -> bool

val query : db -> atom -> (string * const) list list
(** Bindings of the atom's variables, each sorted by variable name; the list
    is sorted too.  Variables starting with [_] are not reported. *)

(** {1 Provenance} *)

type derivation = { rule : string; premises : fact list; absent : atom list }
(** One rule instance: the positive body facts in written order, and the
    negated atoms that were checked to have no match. *)

val derivations : db -> fact -> derivation list
(** In discovery order.  Empty for a base fact, and under [Off]. *)

type proof = { fact : fact; why : why }
and why = Given | By of { rule : string; premises : proof list; absent : atom list }

val explain : db -> fact -> proof option
(** A finite proof tree built from each fact's first derivation.  [None] when
    the fact does not hold, or was derived under [Off]. *)

(** {1 Printing} *)

val string_of_const : const -> string
val string_of_atom : atom -> string
val string_of_fact : fact -> string
val string_of_rule : rule -> string
val string_of_proof : proof -> string
