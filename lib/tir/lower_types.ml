(** AST/typechecker type → TIR type conversion (Wave 3 Task 9: split out of
    [Lower]).

    Houses BOTH type converters side by side, moved verbatim from lower.ml.
    They deliberately disagree on two encodings — this is a FILED bug (see
    specs/analysis/2026-07-01-pipeline-deep-review.md, "lower.ml" section,
    High finding #4: "[lower_ty] vs [convert_ty] disagree"), not something
    this split may fix:
      - Arrow types: [lower_ty] curries a single-arg [Ast.TyArrow(a,b)] into
        [Tir.TFn([a], b)] (never uncurries multi-arg chains); [convert_ty]
        walks a [Typecheck.TArrow] chain and uncurries into [Tir.TFn(params,
        ret)]. A function whose TIR type came from the annotation path and
        one whose type came from the type_map path can therefore disagree on
        arity/shape for the same surface type.
      - [Nat n] types: [lower_ty] encodes [Ast.TyNat n] as
        [TCon("Nat", [TCon(string_of_int n, [])])]; [convert_ty] encodes
        [Typecheck.TNat n] as [TCon(Printf.sprintf "Nat_%d" n, [])]. These two
        TCon shapes can never unify in monomorphization.
    See each function's doc comment below for the cross-reference back to
    this note. Unifying the two converters is explicitly OUT OF SCOPE for
    this split (would be a behavior change); only the move is in scope. *)

module Ast = March_ast.Ast
module Typecheck = March_typecheck.Typecheck

(** A nominal record type's declared type parameters, in order, filled by
    [Lower_decls.lower_type_def].  [Tir.TDRecord] carries no parameter list,
    and a record's field order is not its parameter order, so the
    structural-equality generator ([Llvm_eq]) reads this to instantiate a
    generic record named by a [TCon] (`Cell(String)`). *)
let record_type_params : (string, string list) Hashtbl.t = Hashtbl.create 16

(** Every declared type's parameters, in order (variants as well as
    records), keyed by the TIR type name.  [Tir.TDVariant] / [TDRecord] do
    not record them, and the JS target's structural printer
    ([Js_emit.show_fn]) needs the order to substitute a type's arguments
    into its fields when there are two or more: a JS number cannot say
    whether it was an Int or a Float, so `Pair(1, 2.0)` printed `Pair(1, 2)`. *)
let type_params : (string, string list) Hashtbl.t = Hashtbl.create 64

(** Default type used when no annotation is available. A placeholder
    that will be resolved during monomorphization. *)
let unknown_ty = Tir.TVar "_"

(** The ONE TIR type every builtin handle type lowers to (ocap phase 2):
    [File.Handle], [File.Dir], [Socket], [Listener], [Process] are all the
    runtime's handle box (runtime/march_handle.c), whose kind lives in the
    box, not the type.  The TIR keys types by short name, so a user module's
    own `type Process = P(Int, Int)` (a qualified nominal identity in the
    typechecker, see [Typecheck_nominal.reserved_builtin_names]) would
    otherwise lower to the same [TCon "Process"] as the handle, and Perceus
    would drop a box as that user record.  `$` cannot start a declared type
    name. *)
let handle_tir_name = "$Handle"

let handle_type_names =
  [ "File.Handle"; "File.Dir" ] @ March_typecheck.Typecheck_nominal.reserved_builtin_names

let is_handle_type_name (n : string) : bool = List.mem n handle_type_names

(** The ADTs the backends build in ([Lower.builtin_type_defs]) and key by
    their bare name: their constructor tags, niche layout and impls are the
    builtin's.  A user variant with one of these short names has a qualified
    typecheck identity ([Typecheck_nominal]: `Main.Result` at the entry's top
    level, `Inner.Result` in a nested module), and the TIR keeps that identity
    as the type's name instead of mapping it back to the bare one, so the
    program's `type Result = Won(Int) | Lost` and its `derive Show` are not
    taken for the builtin `Result(a, b)` and its `Show$Result` impl
    (specs/progress/2026-11-11-compiled-derive-on-user-type-named-like-prelude-type.md). *)
let builtin_adt_names = Collision_set.builtin_adt_names

(** True iff the typecheck identity [id] is a user type shadowing a builtin
    ADT, or a stdlib type whose layout the C runtime fixes (`Csv.CsvRow`):
    see [Collision_set.shadows_builtin_adt]. *)
let shadows_builtin_adt : string -> bool = Collision_set.shadows_builtin_adt

(** The TIR name of the user type the name written or declared at [n] means,
    when that type shadows a builtin ADT ([shadows_builtin_adt]). *)
let shadowing_tir_name (n : Ast.name) : string option =
  match March_typecheck.Typecheck_nominal.ref_identity n with
  | Some id when shadows_builtin_adt id -> Some id
  | _ -> None

(** The TIR name of a type the typechecker calls [name], which is not a user
    type's qualified identity.  A bare `CsvRow` is the stdlib's: a user variant
    of that name always has an identity, and a record is unfolded. *)
let bare_tir_name (name : string) : string =
  let bare = March_typecheck.Typecheck_nominal.bare name in
  Option.value ~default:bare (Collision_set.declared_layout_type bare)

(** Whether the type name written at [n] means the stdlib type of
    [Collision_set.declared_layout_types] with its short name: written in the
    stdlib, or by its qualified name. *)
let written_declared_layout (n : Ast.name) : string option =
  match Collision_set.declared_layout_type (Collision_set.short_name n.txt) with
  | Some q when String.equal n.txt q
             || (String.equal n.txt (Collision_set.short_name q)
                 && March_typecheck.Typecheck_builtins.span_is_stdlib n.span) -> Some q
  | _ -> None

(** The TIR name of a reply channel ([Actor.Reply(a)]): an opaque, counted
    heap pointer, the runtime's reply-ref (MARCH_REPLY_REF_TAG). *)
let reply_tir_name = "Actor.Reply"

(** Convert surface types to TIR types.
    Pre-monomorphization, type variables become [TVar].

    See this file's module doc: disagrees with [convert_ty] below on
    [TyArrow] currying and [TyNat] encoding (filed bug, analysis doc lower.ml
    High #4) — do not unify the two. *)
let rec lower_ty (t : Ast.ty) : Tir.ty =
  match t with
  | Ast.TyCon ({ txt = "Int"; _ }, [])    -> Tir.TInt
  | Ast.TyCon ({ txt = "Float"; _ }, [])  -> Tir.TFloat
  | Ast.TyCon ({ txt = "Bool"; _ }, [])   -> Tir.TBool
  | Ast.TyCon ({ txt = "String"; _ }, []) -> Tir.TString
  | Ast.TyCon ({ txt = "Unit"; _ }, [])   -> Tir.TUnit
  | Ast.TyCon (({ txt = name; _ } as n), [])
    when is_handle_type_name name
      && not (March_typecheck.Typecheck_nominal.refers_to_user_decl n) ->
    (* the builtin handle type, not a user type of that short name *)
    Tir.TCon (handle_tir_name, [])
  (* A reply channel; a bare `Reply` means it unless a user type of that name
     is in scope (as in the typechecker's [surface_ty]). *)
  | Ast.TyCon ({ txt = "Actor.Reply"; _ }, args) ->
    Tir.TCon (reply_tir_name, List.map lower_ty args)
  | Ast.TyCon (({ txt = "Reply"; _ } as n), args)
    when not (March_typecheck.Typecheck_nominal.refers_to_user_decl n) ->
    Tir.TCon (reply_tir_name, List.map lower_ty args)
  (* A call request is its actor's message: `Request(Counter, Int)` is a
     Counter_Msg cell. *)
  | Ast.TyCon ({ txt = ("Actor.Request" | "Request"); _ }, [m; _]) ->
    (match m with
     | Ast.TyCon ({ txt; _ }, []) -> Tir.TCon (txt ^ "_Msg", [])
     | _ -> lower_ty m)
  | Ast.TyCon (n, args) when shadowing_tir_name n <> None ->
    Tir.TCon (Option.get (shadowing_tir_name n), List.map lower_ty args)
  | Ast.TyCon (({ txt = name; _ } as n), args) ->
    let name = Option.value ~default:name (written_declared_layout n) in
    Tir.TCon (name, List.map lower_ty args)
  | Ast.TyVar { txt = name; _ }          -> Tir.TVar name
  | Ast.TyArrow (a, b)                   -> Tir.TFn ([lower_ty a], lower_ty b)
  | Ast.TyTuple ts                        -> Tir.TTuple (List.map lower_ty ts)
  | Ast.TyRecord fields                   ->
    let fs = List.map (fun (n, t) -> (n.Ast.txt, lower_ty t)) fields in
    Tir.TRecord (List.sort (fun (a, _) (b, _) -> String.compare a b) fs)
  | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _)                   -> lower_ty t  (* linearity tracked on var *)
  | Ast.TyNat n                           -> Tir.TCon ("Nat", [Tir.TCon (string_of_int n, [])])
  | Ast.TyNatOp _                         -> Tir.TCon ("NatOp", [])  (* placeholder *)
  | Ast.TyChan _                          -> Tir.TCon ("Chan", [])   (* lowered to opaque Chan ptr *)
  | Ast.TyRefine (base, _, _)             -> lower_ty base  (* refinement erases to base in TIR *)

(** Convert AST linearity to TIR linearity. *)
let lower_linearity : Ast.linearity -> Tir.linearity = function
  | Ast.Linear       -> Tir.Lin
  | Ast.Affine       -> Tir.Aff
  | Ast.Unrestricted -> Tir.Unr
  (* Ghost bindings are erased before lowering ([March_desugar.Ghost]). *)
  | Ast.Ghost        -> Tir.Unr

(** Convert an internal typechecker type to a TIR type.
    [Typecheck.TArrow] is curried; we uncurry into [Tir.TFn].

    See this file's module doc: disagrees with [lower_ty] above on
    [TyArrow]/[TArrow] currying and [TyNat]/[TNat] encoding (filed bug,
    analysis doc lower.ml High #4) — do not unify the two. *)
let rec convert_ty (t : Typecheck.ty) : Tir.ty =
  match Typecheck.repr t with
  | Typecheck.TCon ("Int",    []) -> Tir.TInt
  | Typecheck.TCon ("Float",  []) -> Tir.TFloat
  | Typecheck.TCon ("Bool",   []) -> Tir.TBool
  | Typecheck.TCon ("String", []) -> Tir.TString
  | Typecheck.TCon ("Unit",   []) -> Tir.TUnit
  | Typecheck.TCon (name, []) when is_handle_type_name name ->
    (* A user type of that short name has a qualified identity, so an exact
       handle name here is always the builtin ([handle_tir_name]). *)
    Tir.TCon (handle_tir_name, [])
  | Typecheck.TCon ("Actor.Reply", args) ->
    Tir.TCon (reply_tir_name, List.map convert_ty args)
  | Typecheck.TCon ("Actor.Request", [m; _]) -> convert_ty m
  | Typecheck.TCon (name, args) when shadows_builtin_adt name ->
    (* A user type named like a builtin ADT keeps its identity
       ([builtin_adt_names]). *)
    Tir.TCon (name, List.map convert_ty args)
  | Typecheck.TCon (name, args)   ->
    (* A colliding variant's typecheck identity (`A.Note`) is the bare name
       to every backend (see [March_typecheck.Typecheck_nominal]). *)
    Tir.TCon (bare_tir_name name, List.map convert_ty args)
  | Typecheck.TArrow _ as t ->
    let rec collect acc = function
      | Typecheck.TArrow (a, b) -> collect (convert_ty a :: acc) (Typecheck.repr b)
      | ret -> (List.rev acc, convert_ty ret)
    in
    let (params, ret) = collect [] t in
    Tir.TFn (params, ret)
  | Typecheck.TTuple tys ->
    Tir.TTuple (List.map convert_ty tys)
  | Typecheck.TRecord fields ->
    Tir.TRecord (List.map (fun (n, t) -> (n, convert_ty t)) fields)
  | Typecheck.TVar r ->
    (match !r with
     | Typecheck.Unbound (id, _) -> Tir.TVar (Printf.sprintf "_%d" id)
     | Typecheck.Link _ -> assert false)
  | Typecheck.TLin (_, inner) -> convert_ty inner
  | Typecheck.TNat n          -> Tir.TCon (Printf.sprintf "Nat_%d" n, [])
  | Typecheck.TNatOp _        -> Tir.TVar "_natop"
  | Typecheck.TChan _         -> Tir.TCon ("Chan", [])  (* lowered to opaque Chan ptr *)
  | Typecheck.TError          -> Tir.TVar "_err"
  | Typecheck.TRefine (base, _, _) -> convert_ty base  (* refinements erase in TIR *)
