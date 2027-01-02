(** Nominal identity for variant types whose short name is declared at two or
    more module paths of the checked program.

    March has a single global type namespace: a type declared inside a module
    has its BARE name as its identity, so [A.Note] and [B.Note] used to be one
    [TCon "Note"] and unified with each other (a value of one was accepted
    where the other was expected; a [match] over one listed the other's
    constructors; [from_json] could not tell their codecs apart).  See
    specs/progress/2026-11-02-typecheck-conflates-same-short-named-types.md and
    the design section of
    specs/progress/2026-10-03-derive-json-same-short-name-two-modules.md.

    This module gives each such type its own identity: [path ^ "." ^ short]
    (the bare [short] at the entry module's own top level), where [path] is
    the dotted path of nested modules from the entry module ([A], [A.Inner]).
    Only colliding VARIANT types change: a short name declared once has no
    entry here, so a program without a collision typechecks exactly as
    before.  Records unify structurally and keep their bare name, except
    where a record refers to itself and its short name is declared more than
    once: there the cut-off [TCon] is the record's home identity
    ([record_refs]).  Stdlib
    declarations are not counted (they reach a check through the cached
    stdlib env, whose signatures are bare).

    One exception: the RESERVED builtin names ([reserved_builtin_names], the
    ocap phase-2 handle types).  A user variant with one of these names gets
    an identity even when it is the only declaration, and at the top level
    that identity is entry-qualified ([App.Process]), so it is never the bare
    builtin.  A user record or alias with a reserved name keeps its bare name
    in the typechecker (it cannot unify with the builtin TCon), but each
    reference to it is recorded ([refers_to_user_decl]) so the lowering keeps
    it apart from the handle box too.

    The same goes for every BASE name: a type the base environment produces
    ([Typecheck_builtins.builtin_type_names]: `CancelToken`, `Option`, …) or
    a variant type the stdlib declares (`Color` of `Plot`, `Tree` of
    `OrderedMap`).  The base type keeps the bare name (builtin signatures and
    the cached stdlib env spell it so), and a user variant of that short name
    gets an identity of its own, entry-qualified at the top level
    ([Main.CancelToken]), so the two never unify.  Such an identity still
    PRINTS as the short name ([display]) unless a message has to tell it from
    the base type ([with_qualified_display]).  A reference written in a
    stdlib file never resolves to a user declaration.

    Resolution is done ONCE, up front, over the whole AST, by the lexical rule
    a reference follows: a bare [Note] means the innermost enclosing module
    that declares a type [Note]; a qualified [A.Note] means module [A] as seen
    from the innermost enclosing module that has it (the entry module's own
    name is accepted as a prefix too).  The answer is recorded against the
    reference's span, so every consumer that turns a written type into a
    [TCon] ([surface_ty], the env-less prebind of fn signatures, impl heads)
    reads the same identity without knowing the scope it is in.  A
    constructor's argument types are spans inside its declaration, so they
    mean what the declaration meant from every use site.

    The backends never see an identity: [bare] maps it back to the short name
    ([Lower_types.convert_ty]), so TIR, mangling and the CAS see the program
    exactly as before.  The one exception is [from_json]'s result-type
    dispatch ([Json_dispatch]), which both backends already resolve by the
    module-qualified name. *)

open Typecheck_journal
module A = March_ast.Ast

(* Span-keyed tables.  [Ast.span] is plain data, so structural hashing is the
   identity we want.  [refs] holds both written references (a [TyCon]'s name
   span) and declarations (a [DType]'s name span). *)
let refs : (A.span, string) Hashtbl.t = Hashtbl.create 16

(** Written references to a reserved builtin name that resolve, lexically, to
    a user declaration that is not a variant (a record or an alias), which has
    no identity in [refs].  For the current check only. *)
let user_reserved_refs : (A.span, unit) Hashtbl.t = Hashtbl.create 16

(** The entry module of the current check (for [identity_of_path_name]). *)
let current_entry : string ref = ref ""

(** identity -> arity, for the current check only. *)
let arity_tbl : (string, int) Hashtbl.t = Hashtbl.create 16

(** identity -> short name.  Additive across checks: TIR reads it after the
    check that produced the identity (and the LSP / REPL re-check in one
    process), and an identity always maps to the same short name. *)
let short_tbl : (string, string) Hashtbl.t = Hashtbl.create 16

(** identity -> arity of every stdlib variant the last [compute] gave an
    identity (its short name is declared by two or more stdlib modules).
    The stdlib env cache stores this list ([stdlib_identities]) so a warm
    run, which never sees the stdlib declarations, registers the same
    identities as a cold one: a private [ptype] (`Map.HEntry`) has no
    constructors in the env to recover it from. *)
let std_identity_tbl : (string, int) Hashtbl.t = Hashtbl.create 16

let stdlib_identities () : (string * int) list =
  Hashtbl.fold (fun id a acc -> (id, a) :: acc) std_identity_tbl []
  |> List.sort compare

(** span -> identity of every type name written in a stdlib file that the
    last [compute] resolved to a stdlib identity.  A seeded check never walks
    the stdlib, but it still converts the stdlib's surface types (a
    constructor's field types, `Msgpack.Array(List(Value))`), so it needs
    these answers: [compute ~stdlib_refs] puts them back. *)
let std_ref_tbl : (A.span, string) Hashtbl.t = Hashtbl.create 64

(** Spans of the `use` declarations that resolved a type name here (a bare
    `Level` under `use Logger.*`): such an import is used even when no term
    names anything from it ([Typecheck.warn_unused_imports]). *)
let used_use_spans : (A.span, unit) Hashtbl.t = Hashtbl.create 8

let stdlib_refs () : (A.span * string) list =
  Hashtbl.fold (fun sp id acc -> (sp, id) :: acc) std_ref_tbl []
  |> List.sort compare

(** identity -> the short name it prints as: the entry-qualified identity of
    a top-level user variant named like a base type ([Main.Color] prints
    `Color`).  For the current check only.  A reserved handle name is not
    here: it always prints qualified. *)
let display_short : (string, string) Hashtbl.t = Hashtbl.create 16

(** While set, [display] prints every identity in full. *)
let qualified_display : bool ref = ref false

(** Identities of user variants named like a BASE type (a builtin such as
    `List`/`Option`/`Result`, or a stdlib variant): the short name keeps
    meaning the base type outside the declaring module, so the declaration
    must never claim the bare key in a scope's type table.  For the current
    check only. *)
let base_shadow_tbl : (string, unit) Hashtbl.t = Hashtbl.create 16

(** Home identities of RECORDS whose short name is declared at two or more
    places of the checked program (any kind of type), keyed by the span of
    each written reference that lexically means the record: [Main.Kind] for
    the entry module's own record, [Main.T.Node] for one in module [T].
    Records unify structurally, so the identity matters only where a record
    refers to itself: [surface_ty] stops unfolding there at a nominal [TCon],
    and that [TCon] must name the record from every scope, not the bare name
    the flat namespace answers differently in another module
    (specs/progress/2026-11-30-recursive-record-field-loses-its-module.md).
    For the current check only. *)
let record_refs : (A.span, string) Hashtbl.t = Hashtbl.create 16

(** record identity -> short name, for printing ([display]).  For the current
    check only; [short_tbl] has the same pairs for the backends. *)
let record_short : (string, string) Hashtbl.t = Hashtbl.create 16

(** The record identity the type name written at [n] means, if any. *)
let record_ref (n : A.name) : string option =
  if Hashtbl.length record_refs = 0 then None else Hashtbl.find_opt record_refs n.A.span

let is_record_identity (s : string) : bool = Hashtbl.mem record_short s

(** Bare written references to a short name two or more stdlib modules
    declare a variant of (`Level`: `Logger.Level`, `Compress.Gzip.Level`, ...)
    that no enclosing module of the reference declares: they name no one type.
    Keyed by span, with the candidate identities, sorted.  For the current
    check only. *)
let ambiguous_refs : (A.span, string list) Hashtbl.t = Hashtbl.create 8

(** The candidates the bare type name written at [n] could mean, when it is
    ambiguous ([ambiguous_refs]). *)
let ambiguous_ref (n : A.name) : string list option =
  if Hashtbl.length ambiguous_refs = 0 then None
  else Hashtbl.find_opt ambiguous_refs n.A.span

let reset () =
  Hashtbl.reset refs;
  Hashtbl.reset ambiguous_refs;
  Hashtbl.reset record_refs;
  Hashtbl.reset record_short;
  Hashtbl.reset base_shadow_tbl;
  Hashtbl.reset user_reserved_refs;
  current_entry := "";
  Hashtbl.reset arity_tbl;
  Hashtbl.reset std_identity_tbl;
  Hashtbl.reset std_ref_tbl;
  Hashtbl.reset used_use_spans;
  Hashtbl.reset display_short

(** Run [f], a whole-module check nested in a longer session, and put this
    module's per-check tables back as they were.  The REPL checks its inputs
    one declaration at a time against an env whose types have bare names; a
    [check_module] in between (the stdlib prelude's, which a cold `--jit` also
    runs between the program's check and its lowering; the capability check of a
    typed `mod`) left its identities behind, and later inputs then read
    `Config.Error` in an annotation as the identity but its constructors as the
    bare `Error`.  [short_tbl] keeps what [f] added: it is additive. *)
let isolated (f : unit -> 'a) : 'a =
  let save tbl = let copy = Hashtbl.copy tbl in
    fun () -> Hashtbl.reset tbl; Hashtbl.iter (Hashtbl.replace tbl) copy in
  let entry = !current_entry in
  let restore = [
    save refs; save ambiguous_refs; save record_refs; save record_short;
    save base_shadow_tbl; save user_reserved_refs; save arity_tbl;
    save std_identity_tbl; save std_ref_tbl; save used_use_spans;
    save display_short ] in
  Fun.protect f ~finally:(fun () ->
      List.iter (fun r -> r ()) restore; current_entry := entry)

(** How the type-constructor name [s] is printed in a message. *)
let display (s : string) : string =
  match s with
  (* The typed-call builtins print by their surface names. *)
  | "Actor.Reply" when not !qualified_display -> "Reply"
  | "Actor.Request" when not !qualified_display -> "Request"
  | _ ->
  match Hashtbl.find_opt record_short s with
  | Some b when not !qualified_display -> b
  | _ ->
  if !qualified_display || Hashtbl.length display_short = 0 then s
  else match Hashtbl.find_opt display_short s with Some b -> b | None -> s

(** The name the refinement checker knows the type-constructor name [s] by.
    That checker files a datatype under its declared short name and module
    path, as it did before a top-level user type named like a base type had
    an identity, so such an identity ([Main.Tree]) reads as its short name
    there, whatever [qualified_display] says.  Every other name is itself. *)
let refine_name (s : string) : string =
  match Hashtbl.find_opt record_short s with Some b -> b | None ->
  if Hashtbl.length display_short = 0 then s
  else match Hashtbl.find_opt display_short s with Some b -> b | None -> s

(** True iff some identity prints shorter than it is spelled, so two distinct
    types can print alike. *)
let has_short_display () : bool = Hashtbl.length display_short > 0 || Hashtbl.length record_short > 0

(** Run [f] with every identity printed in full ([Main.Color], never
    `Color`): for a message whose two types would otherwise print alike. *)
let with_qualified_display (f : unit -> 'a) : 'a =
  if !qualified_display then f ()
  else begin
    qualified_display := true;
    Fun.protect ~finally:(fun () -> qualified_display := false) f
  end

let is_identity (s : string) : bool = Hashtbl.mem arity_tbl s

(** True iff the identity [s] is a user variant's whose short name is a base
    type's ([base_shadow_tbl]). *)
let shadows_base (s : string) : bool = Hashtbl.mem base_shadow_tbl s

let arity_of (s : string) : int option = Hashtbl.find_opt arity_tbl s

(** The backends' (bare) name for a type-constructor name. *)
let bare (s : string) : string =
  match Hashtbl.find_opt short_tbl s with Some b -> b | None -> s

(** The identity the type name written at [n] resolved to, if it names a
    colliding variant type. *)
let ref_identity (n : A.name) : string option =
  if Hashtbl.length refs = 0 then None
  else Hashtbl.find_opt refs n.A.span

(** The identity of a type declared with name [n]: its qualified identity
    when it collides, else its own name.  Use at every [ci_type] site. *)
let decl_identity (n : A.name) : string =
  match ref_identity n with Some id -> id | None -> n.A.txt

(** Bare names of builtin types that have no declaration anywhere: the
    handle types of ocap phase 2 (spec §6; the dotted [File.Handle] and
    [File.Dir] cannot be declared under their own spelling).  A user variant
    declared with one of these short names always gets a qualified identity,
    even when it is the only declaration, and even at the entry module's top
    level: if it kept the bare name it WOULD be the builtin, and a user module
    could forge a handle by unifying its own type with the box.  [is_reserved]
    is also what the lowering reads to send the builtin, and only the builtin,
    to the reserved TIR handle type. *)
let reserved_builtin_names = [ "Socket"; "Listener"; "Process" ]

let is_reserved (short : string) : bool = List.mem short reserved_builtin_names

(** The stdlib's opaque wrappers over a handle box ([UdpSocket], [TlsConn],
    [TlsCtx], [WsSocket]; [Cap_surface_ty.handle_wrapper_names]).  Unlike a
    reserved name the stdlib DOES declare these, so they are not
    [is_reserved] (the lowering must not treat them as the box): a program's
    own variant of one of these names is forced to a qualified identity like
    any name the stdlib already declares, and a reference to its own record
    of one is recorded in [user_reserved_refs], so the typed remote send
    ([Typecheck_caps.handle_in_message]) can tell the program's type from the
    handle wrapper. *)
let is_handle_wrapper (short : string) : bool =
  List.mem short March_caps.Cap_surface_ty.handle_wrapper_names

(** True iff the written type name [n] (a reserved builtin name, at that
    span) means a declaration of the checked program rather than the
    builtin: a variant's identity or a record/alias reference. *)
let refers_to_user_decl (n : A.name) : bool =
  Hashtbl.mem refs n.A.span || Hashtbl.mem user_reserved_refs n.A.span

let short_of q =
  match String.rindex_opt q '.' with
  | Some i -> String.sub q (i + 1) (String.length q - i - 1)
  | None -> q

let join p s = if p = "" then s else p ^ "." ^ s

(** A type's name relative to the entry module ([Process], [A.Process]) as its
    identity: a reserved name declared at the top level is entry-qualified
    (see [compute]); every other name is its own identity. *)
let identity_of_path_name (q : string) : string =
  if !current_entry <> "" && not (String.contains q '.')
     && Hashtbl.mem arity_tbl (join !current_entry q)
     && not (Hashtbl.mem arity_tbl q)
  then join !current_entry q
  else q

(** The inverse of [identity_of_path_name]: an identity as the entry-relative
    path name both backends name implementations by. *)
let path_name_of_identity (id : string) : string =
  let prefix = !current_entry ^ "." in
  let n = String.length prefix in
  if !current_entry <> "" && String.starts_with ~prefix id then
    let rest = String.sub id n (String.length id - n) in
    if not (String.contains rest '.') && identity_of_path_name rest = id
    then rest else id
  else id

(** Walk [m] and fill the tables.  [is_stdlib] tells a stdlib declaration
    (not counted).  [base] tells the short name of a type the base environment
    or the (cached) stdlib env already has; a stdlib variant declared in [m]
    itself (a check that carries the stdlib's declarations) counts as one too.
    [user_only] says every declaration of [m] is the user's (the stdlib came
    from a cached env).  Called at the start of every whole-module check.

    A NESTED user variant named like a base type gets its identity only when
    the stdlib's own declarations can be told from the user's: [user_only],
    or [m] carries declarations [is_stdlib] accepts.  The stdlib itself
    declares types the base environment names (`Bytes` in `mod Bytes`,
    `CsvRow` in `mod Csv`), always inside a module, and those declarations
    ARE the base types; a check that carries them unmarked (a test harness,
    the browser build) must leave them bare.  A top-level declaration is
    never the stdlib's. *)
let compute ~(is_stdlib : A.span -> bool) ?(base = fun (_ : string) -> false)
    ?(user_only = false) ?(stdlib_identities : (string * int) list = [])
    ?(stdlib_refs : (A.span * string) list = [])
    (m : A.module_) : unit =
  reset ();
  List.iter (fun (sp, id) ->
      Hashtbl.replace refs sp id; Hashtbl.replace std_ref_tbl sp id) stdlib_refs;
  let stdlib_variants : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  let saw_stdlib = ref false in
  let rec collect_stdlib (ds : A.decl list) =
    List.iter (function
        | A.DType (_, n, _, td, _) | A.DAlwaysLinearType (_, _, n, _, td, _)
          when n.A.span <> A.dummy_span && is_stdlib n.A.span ->
          saw_stdlib := true;
          (match td with
           | A.TDVariant _ -> Hashtbl.replace stdlib_variants n.A.txt ()
           | _ -> ())
        | A.DMod (_, _, inner, _) | A.DDescribe (_, inner, _) -> collect_stdlib inner
        | _ -> ()) ds
  in
  collect_stdlib m.A.mod_decls;
  (* A name whose bare spelling is some other type's: a user variant of that
     name is never the bare name. *)
  let forced short =
    is_reserved short || is_handle_wrapper short || base short
    || Hashtbl.mem stdlib_variants short in
  let nested_ok = user_only || !saw_stdlib in
  let forced_at path short =
    is_reserved short || (forced short && (path = "" || nested_ok)) in
  (* Pass 1: every type declaration, per path.  A stdlib variant is
     [`StdVariant]: it counts as a variant only when its short name is
     declared by two or more stdlib modules ([std_colliding]), and as
     [`Other] otherwise, as before.  Its declaration is [None] when it comes
     from the cached stdlib env ([stdlib_identities]) rather than from [m]. *)
  let decls_at : (string * string,
                  [ `Variant of A.name * int | `StdVariant of A.name option * int | `Other ])
      Hashtbl.t =
    Hashtbl.create 64 in
  let std_paths : (string, string list) Hashtbl.t = Hashtbl.create 64 in
  let variant_paths : (string, string list) Hashtbl.t = Hashtbl.create 64 in
  (* A reserved builtin name counts even in a stdlib-owned file: the stdlib
     declares none, so the only such file is an entry checked with
     `--stdlib-source`, which must not own the handle type either. *)
  let user_decl (n : A.name) =
    n.A.span <> A.dummy_span && (not (is_stdlib n.A.span) || is_reserved n.A.txt) in
  let record_decls : (string * string, unit) Hashtbl.t = Hashtbl.create 16 in
  let rec collect path (ds : A.decl list) =
    List.iter (function
        | A.DType (_, n, ps, A.TDVariant _, _)
        | A.DAlwaysLinearType (_, _, n, ps, A.TDVariant _, _) when user_decl n ->
          if not (Hashtbl.mem decls_at (path, n.A.txt)) then begin
            Hashtbl.replace decls_at (path, n.A.txt) (`Variant (n, List.length ps));
            let prev = Option.value ~default:[] (Hashtbl.find_opt variant_paths n.A.txt) in
            Hashtbl.replace variant_paths n.A.txt (path :: prev)
          end
        | A.DType (_, n, ps, A.TDVariant _, _)
        | A.DAlwaysLinearType (_, _, n, ps, A.TDVariant _, _)
          when n.A.span <> A.dummy_span && is_stdlib n.A.span ->
          if not (Hashtbl.mem decls_at (path, n.A.txt)) then begin
            Hashtbl.replace decls_at (path, n.A.txt) (`StdVariant (Some n, List.length ps));
            let prev = Option.value ~default:[] (Hashtbl.find_opt std_paths n.A.txt) in
            Hashtbl.replace std_paths n.A.txt (path :: prev)
          end
        | A.DType (_, n, _, td, _) | A.DAlwaysLinearType (_, _, n, _, td, _) ->
          if not (Hashtbl.mem decls_at (path, n.A.txt)) then begin
            Hashtbl.replace decls_at (path, n.A.txt) `Other;
            (match td with
             | A.TDRecord _ when user_decl n -> Hashtbl.replace record_decls (path, n.A.txt) ()
             | _ -> ())
          end
        | A.DMod (n, _, inner, _) -> collect (join path n.A.txt) inner
        | A.DDescribe (_, inner, _) -> collect path inner
        | _ -> ()) ds
  in
  collect "" m.A.mod_decls;
  (* The stdlib's own colliding variants a cached stdlib env already gave
     identities ([stdlib_identities], `Config.Error`): a user check that does
     not carry their declarations still resolves `Config.Error` to them. *)
  List.iter (fun (id, arity) ->
      let short = short_of id in
      let path = String.sub id 0 (max 0 (String.length id - String.length short - 1)) in
      if path <> "" && not (Hashtbl.mem decls_at (path, short)) then begin
        Hashtbl.replace decls_at (path, short) (`StdVariant (None, arity));
        let prev = Option.value ~default:[] (Hashtbl.find_opt std_paths short) in
        Hashtbl.replace std_paths short (path :: prev)
      end) stdlib_identities;
  (* Short names two or more stdlib modules declare a variant of: each such
     stdlib type gets its module-qualified identity (`Config.Error`,
     `Compress.Error`), so the two never unify. *)
  let std_colliding = Hashtbl.create 8 in
  Hashtbl.iter (fun short paths ->
      if List.length paths >= 2 then Hashtbl.replace std_colliding short ()) std_paths;
  (* A [`StdVariant] whose short name no other stdlib module declares is an
     ordinary declaration of the cached namespace, as before. *)
  let kind_at key =
    match Hashtbl.find_opt decls_at key with
    | Some (`StdVariant _) when not (Hashtbl.mem std_colliding (snd key)) -> Some `Other
    | k -> k in
  let colliding = Hashtbl.create 16 in
  Hashtbl.iter (fun short () -> Hashtbl.replace colliding short ()) std_colliding;
  (* path -> the modules its [use] declarations import, with the selector. *)
  let imports_at : (string, (string * A.use_selector * A.span) list) Hashtbl.t =
    Hashtbl.create 16 in
  let rec collect_uses path (ds : A.decl list) =
    List.iter (function
        | A.DUse (u, sp) ->
          let mpath = String.concat "." (List.map (fun (n : A.name) -> n.A.txt) u.A.use_path) in
          let prev = Option.value ~default:[] (Hashtbl.find_opt imports_at path) in
          Hashtbl.replace imports_at path ((mpath, u.A.use_sel, sp) :: prev)
        | A.DMod (n, _, inner, _) -> collect_uses (join path n.A.txt) inner
        | A.DDescribe (_, inner, _) -> collect_uses path inner
        | _ -> ()) ds
  in
  if Hashtbl.length std_colliding > 0 then collect_uses "" m.A.mod_decls;
  Hashtbl.iter (fun short paths ->
      if List.length paths >= 2 then Hashtbl.replace colliding short ()) variant_paths;
  (* Any declaration of a reserved name, of any kind (the stdlib declares
     none). *)
  Hashtbl.iter (fun (_, short) _ ->
      if is_reserved short then Hashtbl.replace colliding short ()) decls_at;
  (* A user variant named like a base type. *)
  Hashtbl.iter (fun short paths ->
      if List.exists (fun p -> forced_at p short) paths then
        Hashtbl.replace colliding short ()) variant_paths;
  (* A user record whose short name is declared more than once, of any kind
     ([record_refs]). *)
  let record_colliding = Hashtbl.create 8 in
  Hashtbl.iter (fun (_, short) () ->
      let n = Hashtbl.fold (fun (_, s) _ k -> if s = short then k + 1 else k) decls_at 0 in
      if n >= 2 then Hashtbl.replace record_colliding short ()) record_decls;
  if Hashtbl.length colliding = 0 && Hashtbl.length record_colliding = 0 then ()
  else begin
    let entry = m.A.mod_name.A.txt in
    if Hashtbl.length colliding > 0 then current_entry := entry;
    (* A record's home identity: always entry-qualified, so it is never a
       name the flat namespace resolves on its own. *)
    let record_ident path short = join entry (join path short) in
    Hashtbl.iter (fun (path, short) () ->
        if Hashtbl.mem record_colliding short then begin
          let id = record_ident path short in
          Hashtbl.replace record_short id short;
          Hashtbl.replace short_tbl id short
        end) record_decls;
    (* The identity of [short] declared at [path].  A reserved name declared
       at the top level is qualified by the entry module, so it is never the
       bare builtin; elsewhere its path already qualifies it. *)
    let ident path short =
      if forced short && path = "" then join entry short else join path short in
    (* Declarations get their identity. *)
    Hashtbl.iter (fun (path, short) d ->
        match d with
        | `Variant (n, arity) when Hashtbl.mem colliding short ->
          let id = ident path short in
          Hashtbl.replace refs n.A.span id;
          Hashtbl.replace arity_tbl id arity;
          Hashtbl.replace short_tbl id short;
          if forced_at path short && id <> short then
            Hashtbl.replace base_shadow_tbl id ();
          if path = "" && id <> short && not (is_reserved short) then
            Hashtbl.replace display_short id short
        | `StdVariant (n, arity) when Hashtbl.mem std_colliding short ->
          let id = join path short in
          Option.iter (fun (n : A.name) ->
              Hashtbl.replace refs n.A.span id;
              Hashtbl.replace std_ref_tbl n.A.span id) n;
          Hashtbl.replace arity_tbl id arity;
          Hashtbl.replace short_tbl id short;
          Hashtbl.replace std_identity_tbl id arity
        | _ -> ()) decls_at;
    (* [~std]: a reference written in a stdlib file, which means a stdlib
       declaration only. *)
    let identity_at ~std path short =
      match kind_at (path, short) with
      | Some (`Variant _) when not std -> Some (ident path short)
      | Some (`StdVariant _) -> Some (join path short)
      | Some `Other -> None
      | Some (`Variant _) | None -> raise Not_found
    in
    (* [scopes]: enclosing paths, innermost first, ending with "". *)
    let resolve ?(std = false) scopes (txt : string) : string option =
      let short = short_of txt in
      if not (Hashtbl.mem colliding short) then None
      else if std && not (Hashtbl.mem std_colliding short) then None
      else if not (String.contains txt '.') then
        (* A bare name: the innermost enclosing module that declares a type
           of that name (a record or alias there shadows: no identity). *)
        let rec go = function
          | [] -> None
          | p :: rest -> (try identity_at ~std p short with Not_found -> go rest)
        in
        go scopes
      else
        let prefix = String.sub txt 0 (String.length txt - String.length short - 1) in
        let prefixes =
          if prefix = entry then [ "" ]
          else
            let el = String.length entry in
            if String.length prefix > el + 1
               && String.sub prefix 0 (el + 1) = entry ^ "."
            then [ prefix; String.sub prefix (el + 1) (String.length prefix - el - 1) ]
            else [ prefix ]
        in
        let rec go = function
          | [] -> None
          | p :: rest ->
            let found =
              List.find_map (fun pre ->
                  let cand = if pre = "" then "" else join p pre in
                  match kind_at (cand, short) with
                  | Some (`Variant _) when not std -> Some (ident cand short)
                  | Some (`StdVariant _) -> Some (join cand short)
                  | _ -> None) prefixes
            in
            (match found with Some _ -> found | None -> go rest)
        in
        go scopes
    in
    (* The record identity [txt] means, by the same lexical rule as [resolve]:
       the innermost enclosing module that declares a type of that short name,
       when that declaration is a record whose name collides. *)
    let resolve_record scopes (txt : string) : string option =
      let short = short_of txt in
      if not (Hashtbl.mem record_colliding short) then None
      else
        let at p = if Hashtbl.mem record_decls (p, short) then Some (record_ident p short) else None in
        if not (String.contains txt '.') then
          let rec go = function
            | [] -> None
            | p :: rest -> if Hashtbl.mem decls_at (p, short) then at p else go rest
          in
          go scopes
        else
          let prefix = String.sub txt 0 (String.length txt - String.length short - 1) in
          let prefixes =
            if prefix = entry then [ "" ]
            else
              let el = String.length entry in
              if String.length prefix > el + 1
                 && String.sub prefix 0 (el + 1) = entry ^ "."
              then [ prefix; String.sub prefix (el + 1) (String.length prefix - el - 1) ]
              else [ prefix ]
          in
          let rec go = function
            | [] -> None
            | p :: rest ->
              let found =
                List.find_map (fun pre ->
                    let cand = if pre = "" then "" else join p pre in
                    if Hashtbl.mem decls_at (cand, short) then at cand else None) prefixes
              in
              (match found with Some _ -> found | None -> go rest)
          in
          go scopes
    in
    (* Whether [txt], a reserved name, means a NON-variant declaration
       (record, alias) of the program, by the same lexical rule as
       [resolve]. *)
    let resolves_to_other scopes (txt : string) : bool =
      let short = short_of txt in
      if not (String.contains txt '.') then
        let rec go = function
          | [] -> false
          | p :: rest ->
            (match kind_at (p, short) with
             | Some `Other -> true
             | Some (`Variant _ | `StdVariant _) -> false
             | None -> go rest)
        in
        go scopes
      else
        let prefix = String.sub txt 0 (String.length txt - String.length short - 1) in
        let prefixes =
          if prefix = entry then [ "" ]
          else
            let el = String.length entry in
            if String.length prefix > el + 1
               && String.sub prefix 0 (el + 1) = entry ^ "."
            then [ prefix; String.sub prefix (el + 1) (String.length prefix - el - 1) ]
            else [ prefix ]
        in
        List.exists (fun p ->
            List.exists (fun pre ->
                let cand = if pre = "" then "" else join p pre in
                kind_at (cand, short) = Some `Other) prefixes)
          scopes
    in
    (* A bare [txt] naming a stdlib-colliding variant that no enclosing scope
       declares a type of: the stdlib identities it could mean. *)
    let ambiguous scopes (txt : string) : string list option =
      let short = short_of txt in
      if String.contains txt '.' || not (Hashtbl.mem std_colliding short) then None
      else if List.exists (fun p -> Hashtbl.mem decls_at (p, short)) scopes then None
      else
        Some (List.sort compare
                (List.map (fun p -> join p short)
                   (Option.value ~default:[] (Hashtbl.find_opt std_paths short))))
    in
    (* A bare [txt] naming a stdlib-colliding variant that an enclosing
       module imports (`use Logger.*`, `use Logger.{Level}`): that module's
       type, when no enclosing module declares one of the name. *)
    let imported scopes (txt : string) : string option =
      let short = short_of txt in
      if String.contains txt '.' || not (Hashtbl.mem std_colliding short) then None
      else if List.exists (fun p -> Hashtbl.mem decls_at (p, short)) scopes then None
      else
        let admits = function
          | A.UseAll -> true
          | A.UseNames ns -> List.exists (fun (n : A.name) -> n.A.txt = short) ns
          | A.UseExcept ns -> not (List.exists (fun (n : A.name) -> n.A.txt = short) ns)
          | A.UseSingle -> false in
        let found =
          List.concat_map (fun p ->
              List.filter_map (fun (mpath, sel, sp) ->
                  if not (admits sel) then None
                  else match kind_at (mpath, short) with
                    | Some (`StdVariant _) -> Some (join mpath short, sp)
                    | _ -> None)
                (Option.value ~default:[] (Hashtbl.find_opt imports_at p)))
            scopes in
        match List.sort_uniq compare (List.map fst found) with
        | [ id ] ->
          List.iter (fun (_, sp) -> Hashtbl.replace used_use_spans sp ()) found;
          Some id
        | _ -> None
    in
    let note_ambiguous scopes (n : A.name) =
      match imported scopes n.A.txt with
      | Some id -> Hashtbl.replace refs n.A.span id
      | None ->
        match ambiguous scopes n.A.txt with
        | Some ids -> Hashtbl.replace ambiguous_refs n.A.span ids
        | None -> ()
    in
    let record scopes (n : A.name) =
      (* A stdlib file's own references mean the stdlib's types, never a user
         declaration (a check that carries the stdlib's declarations nests
         them under the user's top level).  The reserved names keep the old
         rule: the stdlib declares none, so a stdlib-owned file naming one is
         an entry checked with `--stdlib-source`. *)
      if n.A.span <> A.dummy_span && is_stdlib n.A.span
         && not (is_reserved (short_of n.A.txt)) then begin
        (* ...except a type two stdlib modules declare: a stdlib file's
           reference to it means the stdlib declaration in its own scope. *)
        match resolve ~std:true scopes n.A.txt with
        | Some id ->
          Hashtbl.replace refs n.A.span id;
          Hashtbl.replace std_ref_tbl n.A.span id
        | None -> note_ambiguous scopes n
      end
      else if n.A.span <> A.dummy_span then
        match resolve scopes n.A.txt with
        | Some id ->
          (match Hashtbl.find_opt refs n.A.span with
           | Some id' when id' <> id -> ()   (* a span claimed twice: keep the first *)
           | _ -> Hashtbl.replace refs n.A.span id)
        | None ->
          note_ambiguous scopes n;
          if (is_reserved (short_of n.A.txt) || is_handle_wrapper (short_of n.A.txt))
             && resolves_to_other scopes n.A.txt then
            Hashtbl.replace user_reserved_refs n.A.span ();
          (match resolve_record scopes n.A.txt with
           | Some id -> Hashtbl.replace record_refs n.A.span id
           | None -> ())
    in
    (* Pass 2: every written type, with its lexical scope. *)
    let rec ty sc (t : A.ty) =
      match t with
      | A.TyCon (n, args) -> record sc n; List.iter (ty sc) args
      | A.TyVar _ | A.TyNat _ | A.TyChan _ -> ()
      | A.TyArrow (a, b) | A.TyNatOp (_, a, b) -> ty sc a; ty sc b
      | A.TyTuple ts -> List.iter (ty sc) ts
      | A.TyRecord fs -> List.iter (fun (_, t) -> ty sc t) fs
      | A.TyLinear (_, t) | A.TyScoped t | A.TyNeeds (t, _) -> ty sc t
      | A.TyRefine (t, _, e) -> ty sc t; expr sc e
    and tyo sc = function Some t -> ty sc t | None -> ()
    and param sc (p : A.param) = tyo sc p.A.param_ty
    and expr sc (e : A.expr) =
      let ex = expr sc in
      match e with
      | A.ELit _ | A.EVar _ | A.EHole _ | A.EResultRef _ -> ()
      | A.EApp (f, xs, _) -> ex f; List.iter ex xs
      | A.ECon (_, xs, _) | A.ETuple (xs, _) | A.EBlock (xs, _) | A.EAtom (_, xs, _) ->
        List.iter ex xs
      | A.ELam (ps, b, _) -> List.iter (param sc) ps; ex b
      | A.ELet (b, _) -> tyo sc b.A.bind_ty; ex b.A.bind_expr
      | A.EMatch (s, brs, _) ->
        ex s;
        List.iter (fun (br : A.branch) ->
            Option.iter ex br.A.branch_guard; ex br.A.branch_body) brs
      | A.ERecord (fs, _) -> List.iter (fun (_, e) -> ex e) fs
      | A.ERecordUpdate (r, fs, _) -> ex r; List.iter (fun (_, e) -> ex e) fs
      | A.EField (e, _, _) -> ex e
      | A.EIf (a, b, c, _) -> ex a; ex b; ex c
      | A.ERestrict (es, b, _) -> List.iter ex es; ex b
      | A.EMock (es, h, b, _) -> List.iter ex (es @ [ h ]); ex b
      | A.ECond (arms, _) -> List.iter (fun (a, b) -> ex a; ex b) arms
      | A.EPipe (a, b, _) | A.ESend (a, b, _) -> ex a; ex b
      | A.EAnnot (e, t, _) -> ex e; ty sc t
      | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _)
      | A.ERefineMsg (e, _, _) -> ex e
      | A.EDbg (eo, _) -> Option.iter ex eo
      | A.ELetFn (_, ps, rt, b, _) -> List.iter (param sc) ps; tyo sc rt; ex b
      | A.ELetQ (_, a, b, _) | A.ELetStar (_, a, b, _) -> ex a; ex b
      | A.EProof (p, _) ->
        (match p with
         | A.PAssertBy (e, hs) -> ex e; List.iter ex hs
         | A.PExistsBy (e, witness) -> ex e; ex witness
         | A.PReveal e -> ex e
         | A.PWithFuel (e, _, b) -> ex e; List.iter ex b
         | A.PCalc (e, steps) ->
           ex e;
           List.iter (fun (s : A.calc_step) ->
               ex s.A.cs_rhs; List.iter ex s.A.cs_hint) steps)
    and fn_def sc (d : A.fn_def) =
      tyo sc d.A.fn_ret_ty;
      List.iter (fun (_, t) -> ty sc t) d.A.fn_bounds;
      List.iter (fun (_, es) -> List.iter (expr sc) es) d.A.fn_attr_args;
      List.iter (fun (c : A.fn_clause) ->
          List.iter (function
              | A.FPPat _ -> ()
              | A.FPNamed p -> param sc p
              | A.FPDefault (p, e) -> param sc p; expr sc e) c.A.fc_params;
          Option.iter (expr sc) c.A.fc_guard;
          expr sc c.A.fc_body) d.A.fn_clauses
    and handler sc (h : A.actor_handler) =
      List.iter (param sc) h.A.ah_params; expr sc h.A.ah_body
    and proto_step sc = function
      | A.ProtoMsg (_, _, t, _) -> ty sc t
      | A.ProtoLoop (steps, _) -> List.iter (proto_step sc) steps
      | A.ProtoChoice (_, arms) -> List.iter (fun (_, s) -> List.iter (proto_step sc) s) arms
      | A.ProtoCrashOr (s, ss, _) -> proto_step sc s; List.iter (proto_step sc) ss
      | A.ProtoStop _ | A.ProtoMayCrash _ | A.ProtoRoleNeeds _ -> ()
    and decl path sc (d : A.decl) =
      match d with
      | A.DFn (f, _) -> fn_def sc f
      | A.DLet (_, b, _) -> tyo sc b.A.bind_ty; expr sc b.A.bind_expr
      | A.DType (_, _, _, td, _) | A.DAlwaysLinearType (_, _, _, _, td, _) ->
        (match td with
         | A.TDAlias (t, ps) -> ty sc t; List.iter (fun (_, t) -> ty sc t) ps
         | A.TDVariant vs -> List.iter (fun (v : A.variant) -> List.iter (ty sc) v.A.var_args) vs
         | A.TDRecord fs -> List.iter (fun (f : A.field) -> ty sc f.A.fld_ty) fs)
      | A.DActor (_, _, a, _) ->
        List.iter (fun (f : A.field) -> ty sc f.A.fld_ty) a.A.actor_state;
        List.iter (param sc) a.A.actor_init_params;
        expr sc a.A.actor_init;
        List.iter (handler sc) a.A.actor_handlers;
        Option.iter (handler sc) a.A.actor_on_stop;
        Option.iter (expr sc) a.A.actor_invariant;
        Option.iter (fun (c : A.supervise_config) ->
            List.iter (fun (f : A.supervise_field) ->
                ty sc f.A.sf_ty; List.iter (expr sc) f.A.sf_init_args) c.A.sc_fields)
          a.A.actor_supervise
      | A.DProtocol (_, p, _) -> List.iter (proto_step sc) p.A.proto_steps
      | A.DMod (n, _, inner, _) ->
        let p = join path n.A.txt in
        List.iter (decl p (p :: sc)) inner
      | A.DDescribe (_, inner, _) -> List.iter (decl path sc) inner
      | A.DSig (_, s, _) -> List.iter (fun (_, t) -> ty sc t) s.A.sig_fns
      | A.DInterface (i, _) ->
        List.iter (fun (_, ts) -> List.iter (ty sc) ts) i.A.iface_superclasses;
        List.iter (fun (a : A.assoc_type_decl) -> List.iter (ty sc) a.A.at_constraints)
          i.A.iface_assoc_types;
        List.iter (fun (md : A.method_decl) ->
            ty sc md.A.md_ty; Option.iter (expr sc) md.A.md_default) i.A.iface_methods;
        List.iter (fn_def sc) i.A.iface_laws
      | A.DImpl (i, _) ->
        ty sc i.A.impl_ty;
        List.iter (fun (_, ts) -> List.iter (ty sc) ts) i.A.impl_constraints;
        List.iter (fun (_, t) -> ty sc t) i.A.impl_assoc_types;
        List.iter (fun (_, f) -> fn_def sc f) i.A.impl_methods
      | A.DExtern (e, _) ->
        ty sc e.A.ext_cap_ty;
        List.iter (fun (f : A.extern_fn) ->
            List.iter (fun (_, t) -> ty sc t) f.A.ef_params; ty sc f.A.ef_ret_ty) e.A.ext_fns
      | A.DApp (a, _) ->
        expr sc a.A.app_body;
        Option.iter (expr sc) a.A.app_on_start;
        Option.iter (expr sc) a.A.app_on_stop
      | A.DTest (t, _) -> expr sc t.A.test_body
      | A.DSetup (e, _) | A.DSetupAll (e, _) -> expr sc e
      | A.DUse _ | A.DAlias _ | A.DNeeds _ | A.DProofCap _ | A.DOpts _
      | A.DTransitions _ | A.DDeriving _ | A.DSatisfy _ -> ()
    in
    List.iter (decl "" [ "" ]) m.A.mod_decls
  end

(* ── The dependency typecheck layer's view of these tables ───────────────
   [compute] runs over the whole program, so what it decides for a
   dependency's declarations can change with the project's: a project type
   named like a dependency's makes both identities qualified.  The layer key
   ([Typecheck.check_module_core]) therefore holds everything the check of the
   dependency modules can read here: the name-keyed tables whole, and the
   span-keyed ones without the entries at a span in one of the project's own
   files, which only the project's check looks up.  Sorted, so the bytes do
   not depend on insertion order. *)
let layer_key_view ~(project_file : string -> bool) : string =
  let spans : 'v. (A.span, 'v) Hashtbl.t -> (A.span * 'v) list = fun h ->
    List.sort compare
      (Hashtbl.fold (fun (sp : A.span) v acc ->
           if project_file sp.A.file then acc else (sp, v) :: acc) h []) in
  let names : 'v. (string, 'v) Hashtbl.t -> (string * 'v) list = fun h ->
    List.sort compare (Hashtbl.fold (fun k v acc -> (k, v) :: acc) h []) in
  Digest.to_hex (Digest.string (Marshal.to_string
    ( spans refs, spans user_reserved_refs, !current_entry, names arity_tbl,
      names short_tbl, names std_identity_tbl, names display_short,
      names base_shadow_tbl, spans record_refs, names record_short,
      spans ambiguous_refs ) []))
