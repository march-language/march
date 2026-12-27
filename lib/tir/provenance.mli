(** Source provenance side table ([fn_name -> origin]); see provenance.ml. *)

type derivation =
  | Mono_of of string * Tir.ty list
  | Fusion_of of string * string
  | Hof_spec_of of string * string
  | Defun_of of string
  | Join_point_of of string
  | Inlined_from of string
  | Clone_of of string * string

type origin = {
  src_span : March_ast.Ast.span option;
  host     : string option;
  derived  : derivation list;
  passes   : string list;   (** most recent first *)
}

val reset : unit -> unit
(** Start of [Lower.lower_module]: a fresh table for this module/fragment. *)

val note_span : string -> March_ast.Ast.span -> unit
(** Lowering: the span of a parsed fn under its creation-time name.  Not for
    a local named fn, whose name is not unique: [note_local]. *)

type locals = (string * March_ast.Ast.span) list
(** The local named fns of one top-level fn, in lowering order. *)

val note_local : string -> March_ast.Ast.span -> unit
(** Lowering: a local named fn (`fn go(...)` inside a body), staged for the
    top-level fn whose body is being lowered. *)

val enter_locals : unit -> locals
(** Start staging for one top-level fn's body; returns the enclosing staging
    to hand back to [leave_locals]. *)

val leave_locals : locals -> locals
(** The locals noted since the matching [enter_locals]; restores the
    enclosing staging. *)

val attach_locals : string -> locals -> unit
(** Those locals belong to the top-level fn [name] (its name at this moment;
    [rename] carries them along). *)

val source_name_of_local : string -> string
(** [go$sh3] (a local fn renamed because it shadowed) and [go$dps] (the
    helper TRMC puts beside a modulo-cons [go]) are [go]. *)

val is_dps_local : string -> bool
(** Whether a local fn's name is a TRMC [$dps] helper's. *)

val local_span : host:string -> string -> int -> March_ast.Ast.span option
(** Defun: the span of the [k]-th (from 0) local fn called [name] in the
    top-level fn [host], by [source_name_of_local].  [None] when [host] has
    no such local on record. *)

val rename : old:string -> new_:string -> unit
(** A fn_def was renamed (module prefix, impl mangling, shadow uniquing). *)

val seed_from_lowering : file:string -> Tir.tir_module -> unit
(** End of [Lower.lower_module]: an origin for every final top-level fn. *)

val record :
  string -> ?host:string -> ?from:string -> ?span:March_ast.Ast.span option ->
  ?derived:derivation -> pass:string -> unit -> unit
(** A pass created [name]. [from] copies span/host/derivations from the
    function it was derived from; [host] overrides, else [with_host]'s;
    [span] overrides the span [from] would give ([Some None]: no span of its
    own, so [effective_span] reports the host's). *)

(** The host set by [with_host], for passes that derive a name from it. *)
val current_host : string option ref

val with_host : string -> (unit -> 'a) -> 'a
(** Run [f] with [host] as the default host for [record]. *)

val sweep : pass:string -> Tir.tir_module -> unit
(** After a pass: give every still-unrecorded top-level fn an origin naming
    [pass], so no emitted function lacks one. *)

val find : string -> origin option

val span_of : string -> March_ast.Ast.span option

val effective_span : string -> March_ast.Ast.span option
(** Own span, else the host chain's, else [None]. *)

(** {2 Origins, for the unit partition (package B4)}

    Kept apart from [origin] and never read by [effective_span]: what a
    crash report and the function table print for glue does not change. *)

type glue =
  | Glue_span of March_ast.Ast.span   (** actor lowering: the actor declaration *)
  | Glue_of_fn of string              (** a closure's drop: its apply function *)
  | Glue_of_types of Tir.ty list      (** a type's drop: the types it releases *)

val note_glue : string -> glue -> unit
(** Where compiler-made glue [name] came from.  The first note wins. *)

val note_type : string -> March_ast.Ast.span -> unit
(** A type declaration, under its TIR name (and its bare name). *)

val program_origin : string
(** [""]: the origin of code that belongs to no source file. *)

val type_origin_files : Tir.ty list -> string list
(** The declaring files of the named types in a list of types. *)

val origin_resolver : unit -> string -> string list
(** A memoising function from a TIR function name to the sorted set of
    source files its code depends on ([program_origin] among them when part
    of it belongs to no file).  The rule is in the implementation's comment
    and in specs/progress/2026-12-24-units-by-provenance.md.  Make one per
    use of the tables. *)

val module_file : string option ref

(** [!module_file], as emission reads it: a traced read ([Emit_trace]). *)
val entry_file : unit -> string option
(** The lowered module's source file (set by [seed_from_lowering]). *)

(** A crash report's name for a source file: a stdlib file (its directory
    named "stdlib") as "stdlib/<name>.march", any other as given. *)
val display_file : string -> string

val string_of_span : March_ast.Ast.span -> string

val string_of_derivation : derivation -> string

val render : origin -> string
(** Tab-separated [span host derivations passes]. *)

val render_meta : origin -> string
(** Space-separated [k=v] form for an LLVM metadata string. *)

val all : unit -> (string * origin) list
(** Sorted by name, for tests and the determinism oracle. *)

val dump : out_channel -> unit
(** One [name<TAB>span<TAB>host<TAB>derivations<TAB>passes] line per fn. *)
