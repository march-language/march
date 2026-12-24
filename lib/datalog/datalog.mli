(** A small Datalog engine.

    Stratified negation, comparison filters, integer arithmetic, lattice
    columns, semi-naive bottom-up evaluation, incremental add and retract,
    demand-driven queries and derivation provenance.

    The result of a run does not depend on the order of rules or facts.  A
    program without [:=] always terminates.  One with [:=] terminates when the
    values it computes stop growing; {!run} gives up with {!Diverged} after
    [max_rounds] rounds otherwise.

    The laws are stated as lemmas about a model in [theory.march] (proved by
    z3) and as properties of this engine in [forge/test/test_datalog.ml]. *)

type const = Sym of string | Int of int
type term = Var of string | Const of const
type atom = { pred : string; args : term list }
type cmp = Eq | Ne | Lt | Le | Gt | Ge
type expr = Term of term | Add of expr * expr | Sub of expr * expr | Mul of expr * expr

type literal =
  | Pos of atom
  | Neg of atom  (** A variable whose name starts with [_] is existential here. *)
  | Cmp of cmp * term * term
  | Let of string * expr
      (** [V := e]: bind [V] to an integer result.  If [V] is already bound,
          test that it equals the result. *)

type rule = { label : string; head : atom; body : literal list }
(** A rule with an empty body and a ground head is a fact. *)

type lattice = Min | Max

type source = { rules : rule list; lattices : (string * lattice) list }
(** [lattices] names the relations whose last column is a value that merges:
    the relation keeps one row per key (the other columns), holding the
    smallest or largest value derived for it. *)

type fact = string * const list

type error =
  | Arity_mismatch of { pred : string; expected : int; got : int }
  | Unsafe_variable of { rule : string; var : string }
      (** A head, negated, compared or computed-from variable that nothing binds. *)
  | Unstratified of { pred : string }
      (** [pred] depends on its own negation, or reads a lattice value that
          is still changing in a way that is not monotone (a comparison, a
          join, a key). *)
  | Bad_lattice of { pred : string }
  | Not_an_integer of { rule : string }  (** Arithmetic on a symbol, at run time. *)
  | Diverged of { rounds : int }
  | Parse_error of { line : int; msg : string }

val string_of_error : error -> string

(** {1 Programs} *)

type program

val compile : source -> (program, error) result
(** Check arities, safety, lattice declarations and stratification. *)

val parse : string -> (source, error) result
(** Text syntax:
    {v
    % comment
    depends(app, "http-client").
    reaches(X, Y) :- depends(X, Y).
    [step] reaches(X, Z) :- depends(X, Y), reaches(Y, Z).
    leaf(X) :- node(X), not depends(X, _).
    big(X) :- size(X, N), N >= 100.

    lattice dist min.
    dist(root, 0).
    dist(Y, D) :- dist(X, C), edge(X, Y, W), D := C + W.
    v}
    Variables start with an upper-case letter or [_]; a bare [_] is a fresh
    variable.  [[name]] labels a rule for provenance; the default label is
    [pred#k], the k-th rule for that head.  Arithmetic is [+], [-], [*] with
    parentheses. *)

val of_string : string -> (program, error) result
(** [parse] then [compile]. *)

(** {1 Evaluation} *)

type provenance =
  | Off
  | First  (** One derivation per fact: enough for {!explain}. *)
  | All  (** Every rule instance that derives each fact. *)

type db
(** A database: the given facts and everything the rules derive from them.
    {!add} and {!retract} change it in place. *)

val run : ?provenance:provenance -> ?max_rounds:int -> program -> fact list -> (db, error) result
(** Evaluate to the fixpoint over the program's own facts plus the given ones.
    [provenance] defaults to [First], [max_rounds] to one million per stratum. *)

val facts : db -> string -> const list list
(** All tuples of a relation, sorted. *)

val mem : db -> fact -> bool

val query : db -> atom -> (string * const) list list
(** Bindings of the atom's variables, each sorted by variable name; the list
    is sorted too.  Variables starting with [_] are not reported. *)

(** {1 Changing the facts} *)

type change = { added : fact list; removed : fact list }
(** What became true and what stopped being true, given and derived, sorted. *)

val add : db -> fact list -> (change, error) result
(** Give more facts.  For a program without negation or lattices the work is
    in proportion to what the new facts derive.  Otherwise the database is
    evaluated again from nothing.  Either way the result equals a fresh
    {!run} over all given facts. *)

val retract : db -> fact list -> (change, error) result
(** Take given facts back (a fact that was not given is ignored).  A fact that
    the rules still derive stays true.  Same cost rule and same guarantee as
    {!add}; the incremental path is delete-and-re-derive. *)

(** {1 Provenance} *)

type derivation = { rule : string; premises : fact list; absent : atom list }
(** One rule instance: the positive body facts in written order, and the
    negated atoms that were checked to have no match. *)

val derivations : db -> fact -> derivation list
(** In discovery order.  Empty for a fact that is only given, and under [Off]. *)

type proof = { fact : fact; why : why }
and why = Given | By of { rule : string; premises : proof list; absent : atom list }

val explain : db -> fact -> proof option
(** A finite proof tree built from each fact's first derivation.  [None] when
    the fact does not hold, or was derived under [Off]. *)

(** {1 Demand} *)

val demand : source -> atom -> source * atom
(** [demand src q] rewrites [src] (magic sets) so that evaluating it derives
    only what the query [q] needs, and returns the atom to query in its place.
    The constants in [q] are the bound arguments.  The answers are the same as
    for [q] on [src].  Rewritten relations get new names: see {!base_pred}.
    A query on a relation that is a lattice, is negated somewhere, or feeds
    one of those is returned unchanged. *)

val base_pred : string -> string
(** The relation a rewritten name stands for; any other name unchanged. *)

val is_demand_pred : string -> bool
(** True for the bookkeeping relations {!demand} adds ("who asked for what"). *)

(** {1 Lattices} *)

val const_le : const -> const -> bool
(** The total order behind [min] and [max]: integers by value, symbols by
    text, every integer below every symbol. *)

val join : lattice -> const -> const -> const

(** {1 Printing} *)

val string_of_const : const -> string
val string_of_atom : atom -> string
val string_of_fact : fact -> string
val string_of_rule : rule -> string
val string_of_proof : proof -> string
