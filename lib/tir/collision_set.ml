(** Collision-set computation for same-short-name types declared in
    different modules — the shared input to Stage 3's three consumers
    (global ctor tags, forced-Boxed repr, dispatch-function codegen /
    mono routing). Computed ONCE per compilation from the module-qualified
    [TDVariant]/[TDRecord] names lowering already produces for
    nested-module type declarations (see [lower.ml]'s [DType] arm under
    [DMod], which sets a type's TIR name to [prefix ^ tname.txt]).

    A short name with only ONE declaring module is the common case and
    must be absent from the returned table (not present with a
    single-element list) — every consumer's collision-conditional gate is
    "member of this table", so the empty/absent case must be cheap and
    exact. *)

let short_name (qualified : string) : string =
  match String.rindex_opt qualified '.' with
  | None -> qualified
  | Some i -> String.sub qualified (i + 1) (String.length qualified - i - 1)

let type_def_name : Tir.type_def -> string = function
  | Tir.TDVariant (n, _) -> n
  | Tir.TDRecord (n, _) -> n
  | Tir.TDClosure (n, _) -> n

(** short_name -> list of full (qualified-or-bare) declaring names, ONLY for
    short names declared 2+ times. *)
let compute_from (type_defs : Tir.type_def list) : (string, string list) Hashtbl.t =
  let by_short : (string, string list) Hashtbl.t = Hashtbl.create 16 in
  List.iter (fun td ->
      let name = type_def_name td in
      let sn = short_name name in
      let existing = match Hashtbl.find_opt by_short sn with Some l -> l | None -> [] in
      (* Dedup exact-name repeats (e.g. stdlib_context + user module both
         registering the same qualified name) — only DISTINCT full names
         count as a collision. *)
      if not (List.mem name existing) then
        Hashtbl.replace by_short sn (name :: existing)
    ) type_defs;
  let result = Hashtbl.create 16 in
  Hashtbl.iter (fun sn names -> if List.length names >= 2 then Hashtbl.replace result sn names)
    by_short;
  result

(** The builtin ADTs ([Lower.builtin_type_defs]), by their exact bare TIR
    name.  The C runtime builds and reads their values (`string_to_int`'s
    niche-encoded `Option(Int)`, a builtin's `List`), so their layout and
    constructor tags are fixed and a same-short-name user type
    ([Lower_types.builtin_adt_names]: `Inner.Option`, `Main.Result`) never
    makes them colliding.  Forcing the builtin `Option` Boxed and globally
    tagged beside a user `type Option(a)` read `string_to_int`'s raw pointer
    as a tagged cell: SIGSEGV
    (specs/progress/2026-11-11-compiled-derive-on-user-type-named-like-prelude-type.md).
    The user type itself still collides, so it is Boxed and globally tagged
    everywhere. *)
let builtin_adt_names = [ "Option"; "Result"; "List" ]

(** Stdlib types whose values the C runtime builds in their DECLARED layout
    rather than as a tagged cell, by their exact TIR name.  Each entry names
    the C function that commits to it:
    - [Csv.CsvRow] ([CsvEof | Row(List(String))], a niche):
      [march_csv_next_row] returns raw NULL for [CsvEof] and the bare payload
      for [Row] (test/native/csv_niche_row.march).

    Pinning tags does not help such a type: a same-short-name user type
    ([type CsvRow = ...]) used to make the whole short name colliding, which
    forces it Boxed, and compiled code then read a tag byte out of the
    runtime's NULL.  So, like a builtin ADT, it never collides, and the user's
    type keeps a TIR name of its own ({!shadows_builtin_adt}).
    [Lower_types] spells every reference to the stdlib type with the name
    here, so a bare `CsvRow` left in TIR is only ever a user's record.
    specs/progress/2026-12-21-user-csvrow-breaks-csv-layout.md *)
let declared_layout_types = [ "Csv.CsvRow" ]

(** The type of {!declared_layout_types} with short name [short], if any. *)
let declared_layout_type (short : string) : string option =
  List.find_opt (fun q -> String.equal (short_name q) short) declared_layout_types

(** Stdlib variant types the C runtime builds or reads by constructor tag,
    by their exact TIR name: a builtin hands back a `File.FileError` cell
    tagged by its declaration index (`FILEERR_*` in runtime/march_runtime.h),
    `Actor.call` an `Actor.CallFailure` (`CALLERR_*`), the authority slot
    `Authority.Layer`s (runtime/march_authority.c), and so on.

    Such a type keeps its declaration-index tags when another module declares
    a type with the same short name ({!keeps_declared_tags}); only the other
    type takes tags from the collision range.  Before, a user
    `type FileError` made `File.FileError` colliding too, renumbered it to
    0x02000000.., and compiled code matched the runtime's `NotFound` (tag 0)
    against the renumbered tag: SIGSEGV.  The tags in one collision group
    stay pairwise distinct, because the collision range never overlaps the
    declaration-index range.  The type is still forced Boxed like the rest of
    its group ([Kind.repr_of]), which is the layout the runtime builds for
    every type listed here.

    test/test_ctor_tags.ml derives the runtime-facing types (every stdlib
    variant a builtin's signature names, its constructor fields' types, and
    every name runtime/*.c registers a type id for) and fails when one is
    missing here, when two listed types share a short name, or when a listed
    type's tags move beside a same-short-name type. *)
let runtime_built_types = [
  "Actor.CallFailure";
  "Authority.Arg"; "Authority.CapEntry"; "Authority.Layer";
  "CapError"; "CapLimit";
  "Csv.CsvError";
  "File.FileError"; "File.FileKind"; "File.FileStat";
  "Http.Header";
  "IOList.IOList";
  "Json.JsonValue";
  "Process.ProcessResult";
  "WebSocket.SelectResult"; "WebSocket.WsFrame";
]

(** True for a type in [runtime_built_types]: its constructors keep their
    declaration-index tags even when the type is colliding. *)
let keeps_declared_tags (name : string) : bool = List.mem name runtime_built_types

(** A REPL/JIT session's collision set, fixed when its precompiled stdlib
    prelude is loaded.  Whether a type collides decides its constructor tags
    and whether it may be unboxed, and the prelude was compiled with the set
    its own types give.  Recomputed per fragment, the set changed as soon as
    a session declared or imported a type sharing a short name with a stdlib
    type (a notebook's `Chart` beside `Plot.Chart`): the stdlib type became
    colliding, was renumbered, and code compiled afterwards no longer matched
    the values the prelude built (a JsonStream `EvObjStart` never matched).
    While set, [compute] returns it, so every fragment of the session agrees
    with the prelude; a type new to the session that shares a short name
    only with other new types is treated as not colliding.  [None] in any
    ordinary compile. *)
let frozen : (string, string list) Hashtbl.t option ref = ref None

(** Run [f] with [frozen] also holding the collisions among [declared], the
    full names of every type a whole program declares (`march --jit FILE`).
    Only short names that no variant of [prelude] has are added: the prelude's
    layouts stay as it was compiled (a record has no tags to change).  A session that compiles one input after
    another cannot do this, because code compiled before the second
    declaration has already laid the first type out as not colliding. *)
let with_program ~(prelude : Tir.type_def list) (declared : string list) (f : unit -> 'a) : 'a =
  match !frozen with
  | None -> f ()
  | Some cs as saved ->
    let taken = Hashtbl.create 256 in
    List.iter (function
        | Tir.TDVariant (n, _) -> Hashtbl.replace taken (short_name n) ()
        | Tir.TDRecord _ | Tir.TDClosure _ -> ()) prelude;
    let own = compute_from (List.map (fun n -> Tir.TDVariant (n, [])) declared) in
    let cs = Hashtbl.copy cs in
    Hashtbl.iter (fun sn names ->
        if not (Hashtbl.mem taken sn) then Hashtbl.replace cs sn names) own;
    frozen := Some cs;
    Fun.protect ~finally:(fun () -> frozen := saved) f

let compute (type_defs : Tir.type_def list) : (string, string list) Hashtbl.t =
  match !frozen with
  | Some cs -> cs
  | None -> compute_from type_defs

let is_colliding (cs : (string, string list) Hashtbl.t) (name : string) : bool =
  not (List.mem name builtin_adt_names)
  && not (List.mem name declared_layout_types)
  && Hashtbl.mem cs (short_name name)

(** A user type that shares its short name with a builtin ADT
    (`Main.Option`, `Shapes.Result`) or with a stdlib type of
    [declared_layout_types] (`Main.CsvRow`): qualified, and not that type
    itself.  Such a name must never be folded to its short form, which would
    name the other type and its fixed layout. *)
let shadows_builtin_adt (name : string) : bool =
  String.contains name '.'
  && (let short = short_name name in
      List.mem short builtin_adt_names
      || (match declared_layout_type short with
          | Some q -> not (String.equal q name)
          | None -> false))
