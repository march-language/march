(** Kind — the per-type table.

    One record per MONOMORPHIC type answering every "what can a value of this
    type do?" question the backend asks: how it is laid out, how it is
    represented, whether Perceus counts it, whether Borrow may borrow it,
    whether it can sit in a niche slot, and what it (deeply) contains.

    A [table] is a VALUE built once per module from the module's type
    definitions and threaded explicitly.  It replaces the per-call-site
    predicates that used to live in [Rc_types] and [Repr] and the
    process-global unboxed registry [Repr] carried between the Milestone-3
    unboxing work and this module's introduction.

    Design: specs/2026-09-10-type-kinds-design.md. *)

(** Runtime representation of a [TCon] — moved here from [Repr] verbatim.
    [Repr.repr] is a type-equal re-export so [Repr.Boxed] &c. keep compiling. *)
type repr =
  | Boxed                                           (* heap cell with RC header + tag *)
  | Newtype of Tir.ty                               (* represented as raw payload *)
  | Niche   of { payload : Tir.ty; tagged : bool } (* None=0, Some(x)=x *)
  | Unboxed of { ctor : string; fields : Tir.ty list }
    (* inline LLVM struct value; no cell, no RC *)

(** Where a value of the type lives.  Informational in this version: no pass
    reads it.  It must simply be total over [Tir.ty]. *)
type layout =
  | Imm              (** i64 register: Int, Bool, Unit, Atom *)
  | Flt              (** double register; boxed at an erased slot *)
  | Vec of int       (** SIMD vector; the int is the runtime kind tag *)
  | Agg of string    (** inline LLVM struct value; the ["%ub.T"] name *)
  | Heap             (** RC'd pointer: String, TPtr, boxed TCon, closure *)
  | Cell             (** tuple / record: heap cell, RC reconciled per field *)
  | Erased           (** TVar: uniform slot, conservatively heap *)

type kind = {
  layout       : layout;
  repr         : repr;         (** [Boxed] for every non-[TCon] *)
  llvm_ty      : string;       (** the one LLVM spelling; was [Llvm_ctx.llvm_ty] *)
  needs_rc     : bool;         (** Perceus's question — was [Rc_types.needs_rc] *)
  borrowable   : bool;         (** Borrow's question — was [Rc_types.borrow_eligible];
                                   deliberately differs from [needs_rc] on four
                                   constructors, see the module doc in kind.ml *)
  niche_ok     : bool;         (** never raw 0, so usable as a niche payload *)
  needs_tag    : bool;         (** scalar that must be [(v<<1)|1] in a ptr slot *)
  closure_free : bool;         (** DEEP: no [TFn] reachable through fields *)
  float_free   : bool;         (** DEEP: no [TFloat] reachable through fields *)
  resource_free : bool;        (** DEEP: no native [resource] handle reachable *)
}

type table

(** Build the table for a module.  [unboxing:false] classifies every type
    Boxed (what the REPL/JIT need, and what [MARCH_NO_UNBOX] selects).
    [externs] excludes types crossing an extern signature from unboxing. *)
val build :
  ?externs:Tir.extern_decl list ->
  ?unboxing:bool ->
  collision_set:(string, string list) Hashtbl.t ->
  Tir.type_def list -> table

(** Same unboxed decision, new [type_defs], fresh memo.  The pipeline decides
    the unboxed set once (after Defun) and later passes may still ADD type
    definitions; rebinding keeps the emitter on the passes' answer while
    letting shape lookups see the final list. *)
val rebind :
  ?collision_set:(string, string list) Hashtbl.t ->
  table -> Tir.type_def list -> table

(** No type definitions, nothing unboxed. *)
val empty : table

(** The table for a module compiled on its own: built from its own
    [tm_types] and [tm_externs].  [Contract_pipeline] builds the real one
    once and threads it; this is what a standalone caller (a test, the
    REPL with [~unboxing:false]) uses so every pass it runs agrees. *)
val of_module : ?unboxing:bool -> Tir.tir_module -> table

val type_defs : table -> Tir.type_def list
val collision_set : table -> (string, string list) Hashtbl.t

(** The kind of a monomorphic type.  Memoised per table. *)
val of_ty : table -> Tir.ty -> kind

(* ── The individual classifiers behind [of_ty] ───────────────────────────
   Exposed so the transitional wrappers in [Repr] / [Rc_types] can answer
   one question without computing the whole record.  Each is the verbatim
   port of the function it replaces; [of_ty] is defined in terms of them. *)

val repr_of : table -> Tir.ty -> repr
val niche_payload_ok : table -> Tir.ty -> bool
val payload_needs_tag : table -> Tir.ty -> bool
val needs_rc_of : table -> Tir.ty -> bool
val borrowable_of : table -> Tir.ty -> bool
val llvm_ty_of : table -> Tir.ty -> string

(* ── Shape helpers, unchanged in meaning from [Repr] ─────────────────── *)

val find_variant : table -> string -> (string * Tir.ty list) list option
val is_actor_struct_type : table -> string -> bool

(** [is_actor_struct_type] for a pass that has the type list and no table
    (building one costs a walk of every type). *)
val declares_actor_struct : Tir.type_def list -> string -> bool

(** True iff [name] is a nominal record type ([TDRecord]) of this module,
    actor structs excluded.  Perceus drops such a value at scope end exactly
    like a structural record; see [Perceus_core.is_aggregate_ty]. *)
val is_record_type : table -> string -> bool

(** Declared fields of a nominal record type, [None] for anything else. *)
val record_fields : table -> string -> (string * Tir.ty) list option

(** [record_fields] for a record named by its SHORT name ([Ops] for
    [Session.Ops]): the one record with that last segment, field types spelled
    bare; [None] when none or several match, or a variant shares the name. *)
val record_fields_short : table -> string -> (string * Tir.ty) list option
val is_niche_shaped : table -> string -> bool
val niche_repr_of_concrete : table -> string -> repr option

(* ── Unboxed-aggregate registry queries, unchanged in meaning ───────── *)

(** The ONE spelling every name-keyed query in this module uses for a type:
    its short name, which is the spelling construction uses, except for the
    types the C runtime builds in their declared layout ([CsvRow]), which
    resolve to their declaration.  See the section comment in kind.ml. *)
val canonical_name : table -> string -> string

val canonical_ty : table -> Tir.ty -> Tir.ty

(** The declaration a name refers to, for shape questions (what a value
    contains), which do not depend on its layout.  Resolves the opposite way
    to [canonical_name]: exact name, else the unique declaration with that
    short name. *)
val declaration_of : table -> string -> string

(** True iff the name denotes a native [resource] handle type (a variant
    with no constructors, which only `resource X` produces). *)
val is_resource_name : table -> string -> bool

val unboxed_of_type_name : table -> string -> (string * Tir.ty list) option
val unboxed_of_llvm_ty : table -> string -> (string * string * Tir.ty list) option
val unboxed_types : table -> (string * string * Tir.ty list) list
val unboxed_llvm_name : string -> string
val is_scalar_field : Tir.ty -> bool

(** The runtime kind tag of a SIMD vector type name ([F32x4] .. [U8x16],
    module prefix ignored); [None] for any other name. *)
val simd_tag_of_name : string -> int option
val max_unboxed_arity : int

(** Everything a query of the table can depend on, as one marshalled value
    in a fixed order (the pre-emit key of the object store,
    [March_cas.Unit_key]).  The memo of answered queries is not in it. *)
val facts : table -> string
