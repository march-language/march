(** Drop — deep-drop synthesis for aggregates released without destructuring.

    {1 The gap this closes}

    March frees an aggregate by DESTRUCTURING it.  When a [case] arm owns its
    scrutinee, [llvm_case.ml] emits [march_decrc_freed] on the box and, on the
    shared (RC > 1) path, dups each extracted heap field — so the box's
    references to its children are either inherited by the extracted locals
    (unique path) or compensated (shared path).  That path is correct and is
    the only one that reclaims a whole structure.

    A BARE [EDecRC] on a container that is never destructured had no such
    treatment.  It lowers to [march_decrc_local], which is [free(p)] with no
    child decrements ([runtime/march_runtime.c]) — so the container's children
    are orphaned.  Perceus emits exactly this shape whenever the consumer only
    BORROWS the container and the owner is left to drop it:

    {v
      let parts = String.split(buf, ",")   -- owner
      sum_lens(parts, 0)                   -- borrows
      dec_rc parts                         -- frees ONE cons cell; rest leaks
    v}

    Measured on a 60-iteration split/consume loop: 9,000,126 string allocations
    against 3 frees, RSS growing ~9.3 MB per iteration.  It is not specific to
    traversal — a consumer that ignores its list argument entirely leaks
    identically, because the leak is in the OWNER's drop, not the consumer.

    {1 The approach}

    For each variant type [T] that owns heap children, synthesize

    {v
      fn __drop$T(x : T) : Unit =
        case x of
        | Nil()       -> dec_rc x
        | Cons(h, t)  -> dec_rc x ; __drop$String(h) ; __drop$T(t)
    v}

    and rewrite every bare [EDecRC v] whose type is such a [T] into
    [__drop$T(v)].

    Synthesizing in TIR rather than emitting LLVM by hand buys three things:

    - {b The RC protocol is inherited, not reimplemented.}  The leading
      [dec_rc x] is the arm's scrutinee dec, so [llvm_case.ml]'s
      [strip_scrut_decrc] path applies verbatim: it becomes
      [march_decrc_freed(x)] plus shared-path field dups.  When the box is
      shared the fields are dup'd and the arm's own drops undo that (net
      zero, box merely decremented); when it is unique the box is freed and
      the arm's drops release the children it owned.  Both cases fall out of
      machinery that is already covered by tests — this pass does not decide
      when it is safe to free anything.

    - {b No stack overflow on long spines.}  The recursive field's drop is in
      TAIL position, so [__drop$T] is self-tail-recursive and [llvm_tco.ml]
      turns it into a loop.  A hand-written LLVM drop would recurse once per
      cons cell and die on a 150K-element list.

    - {b Representation is handled once.}  An [ECase] already lowers correctly
      for Boxed, Niche and Newtype scrutinees; hand-rolled IR would duplicate
      that decision table (the class of bug [llvm_eq.ml]'s Newtype/Niche arms
      exist to fix).

    {1 What is deliberately NOT dropped}

    - {b Newtype- and Niche-repr types} (see [needs_deep_drop]).  A newtype has
      no wrapper cell — the value IS its payload — and several stdlib types in
      that shape ([Bytes]) are built by the C runtime to a layout this pass
      must not assume it can destructure.  Conservative for now; widening to
      Niche (so a dropped [Option(String)] releases its payload) is a separate,
      independently-testable step.
    - {b Actor message types.}  [Repr] forces these to Boxed for DISPATCH
      reasons (so a foreign message carries a discriminant), not because of
      their own layout, and their cells are handled by the actor plane rather
      than by ordinary ownership — so this pass keeps its hands off them.

      Same-short-name COLLIDING types are deliberately NOT excluded, even
      though [Repr] force-Boxes them for the same dispatch-flavoured reason.
      Excluding them left a large hole: a user type as ordinarily named as
      [Tree] collides with [OrderedMap.Tree]/[SortedSet.Tree], and discarding
      one leaked its whole spine (467 MB over 160 build-and-discard
      iterations, versus 90 MB — allocator high-water, zero live objects —
      once included).  The generated [ECase] resolves its branch tags exactly
      as a hand-written [match] on the same type does, including the
      globally-unique tags a colliding type's constructors get, so nothing
      about the collision changes what this pass emits.
    - {b Tuples and records.}  [Rc_types.needs_rc] is FALSE for [TTuple] and
      [TRecord] by design — Perceus never emits inc/dec on those aggregates at
      all, reconciling at the field level instead — so there is no bare
      [EDecRC] on them for this pass to rewrite.  Their drop story is a
      separate question, untouched here.

    {1 Closure environments}

    A defunctionalized closure is an [EAlloc] of a [TDClosure] struct —
    [alloc $Clo_f$7(f$apply$7, capture1, capture2)] — and releasing that cell
    had the same shallow-free problem, with a much wider blast radius: EVERY
    value a lambda captured leaked.  A thousand closures each capturing a 1 MB
    array, called once and dropped, held 1.07 GB resident.

    The release site cannot be typed its way out of: inside the lifted
    [f$apply$7] the environment is the parameter [$clo : Ptr(Unit)], and at an
    outer site a closure value carries a function type.  But an apply function
    corresponds to exactly ONE [$Clo_...] definition, and it has already loaded
    every capture it uses into a local — so it needs no layout knowledge at
    all, only an answer to "did MY release of the environment free it?".
    [rewrite_apply_clo_drop] asks exactly that: it rewrites the [dec_rc $clo]
    Perceus splices in ([Perceus.insert_apply_fn_clo_drop]) to
    [let $freed = march_decrc_freed($clo)] — same reference, same instant, only
    now remembered — and prefixes every TAIL with
    [case $freed of True -> drop c1 ; drop c2 | _ -> ()] over those locals.

    {b The release moves to the tails; the deep half rides with it.}  The
    captures are BORROWED from the environment ([Perceus.collect_closure_fvs]
    puts each [let a = $clo.$fvN] binding in the borrowed set, so nothing in the
    body releases one) and the body reads them well after the splice point, so
    a release deepened IN PLACE frees a value the body is about to read.  Nor
    can the release stay at the splice point with only the child releases
    deferred (the shape this pass had until 2026-11-12): a borrowed read is only
    safe while THIS frame still holds the environment, and once its release has
    run without freeing, a concurrent holder may be the one that frees it.
    [Parallel.pmap] calls one closure from several workers; worker A released,
    worker B's release freed the environment and dropped the captured array at
    its tail, and A was still reading it (SIGSEGV, [native_arr_pmap_capture]).
    So the release is placed at each tail, after the last read: in front of a
    tail that reads no capture (a branch, not post-call work, so a tail call
    stays one and llvm_tco still folds a self-recursive apply function into a
    loop), and after any other one.  See [rewrite_apply_clo_drop].

    {b Still shallow:} a bare [EDecRC] on a closure value at an outer site (a
    closure dropped without ever being applied, or extracted from a data
    structure).  Its type there is a function type, which names no layout, and
    the environment is not in hand to read captures out of; resolving it would
    need a runtime table keyed by the code pointer in field 0.  That is the
    conservative direction — leak, never crash. *)

(* Type parameters of a variant, in order of first appearance in its
   constructor field types.  Mirrors llvm_toplevel.ml's build_ctor_info, which
   derives ctx.type_params the same way: TDVariant carries no explicit
   parameter list, so the ordering convention has to be reproduced rather than
   read off. *)
let type_params_of (ctors : (string * Tir.ty list) list) : string list =
  let seen = Hashtbl.create 4 in
  let acc = ref [] in
  let rec collect = function
    | Tir.TVar n ->
      if not (Hashtbl.mem seen n) then begin
        Hashtbl.add seen n (); acc := n :: !acc
      end
    | Tir.TCon (_, args) -> List.iter collect args
    | Tir.TFn (ps, r) -> List.iter collect ps; collect r
    | Tir.TTuple ts -> List.iter collect ts
    | Tir.TPtr t -> collect t
    | _ -> ()
  in
  List.iter (fun (_, ftys) -> List.iter collect ftys) ctors;
  List.rev !acc

let rec apply_subst (subst : (string * Tir.ty) list) (ty : Tir.ty) : Tir.ty =
  match ty with
  | Tir.TVar n -> (match List.assoc_opt n subst with Some t -> t | None -> ty)
  | Tir.TCon (n, args) -> Tir.TCon (n, List.map (apply_subst subst) args)
  | Tir.TFn (ps, r) -> Tir.TFn (List.map (apply_subst subst) ps, apply_subst subst r)
  | Tir.TTuple ts -> Tir.TTuple (List.map (apply_subst subst) ts)
  | Tir.TPtr t -> Tir.TPtr (apply_subst subst t)
  | _ -> ty

(* A name-safe key for a monomorphic type.  Only needs to be injective over
   the types that reach it, up to renaming a residual type variable, and the
   same in every build of the same program.

   A residual type variable is spelled by its POSITION, first appearance
   first ([List(a)] -> [List_V0], [(b, a, b)] -> [T3_V0_V1_V0]), never by its
   name.  Its name is a typechecker fresh-variable id ([_53272]) that depends
   on how much was inferred before, so spelling it moved the drop glue's
   symbol ([__drop$List_V_53272] vs [__drop$List_V_53278]) after an unrelated
   edit (specs/progress/2026-10-07-drop-glue-name-carries-tvar-id.md).  Types
   that differ only by such a renaming now share one key, so their drop
   functions merge.  Lowering's placeholder [TVar "_"] keeps its own
   spelling ([V_]); see the arm below.  That is sound: this pass treats every [TVar] alike (an
   erased slot, released by a bare [EDecRC]), so two alpha-equivalent types
   get alpha-equivalent drop functions. *)
let mangle = Tir_names.drop_type_key

type env = {
  type_defs     : Tir.type_def list;
  collision_set : (string, string list) Hashtbl.t;
  k_table       : Kind.table;   (* the per-type table; see specs/2026-09-10-type-kinds-design.md *)
  (* mangled type -> synthesized fn name.  Populated BEFORE the body is built
     so a recursive type's own drop call resolves instead of recursing
     forever during synthesis. *)
  names         : (string, string) Hashtbl.t;
  (* mangled type -> its depth-taking drop ([__dropd$T]), for each type that
     needs one ([needs_depth]).  Registered with [names], before the
     body is built. *)
  dnames        : (string, string) Hashtbl.t;
  updates       : (string, unit) Hashtbl.t;   (** in-place update functions built *)
  mutable fns   : Tir.fn_def list;
  mutable ctr   : int;
  (* Locals of the function being rewritten that are bound to the RESULT of a
     call or an allocation, i.e. owned outright.  Reset per function. *)
  owned_locals  : (string, unit) Hashtbl.t;
  (* Closure environments bound in the function being rewritten, by the
     bound name, with the heap captures the allocation moved into them.
     Reset per function; see [dead_clo_release]. *)
  clo_caps      : (string, Tir.var list) Hashtbl.t;
  (* Case binders that lowering left erased (a [TVar]) although the
     scrutinee's type names theirs: a wildcard [_] in a tuple or constructor
     pattern ([(None, _) -> st]).  A release of such a binder knows no layout
     and stayed shallow, so a [Deque] dropped that way freed its cell and
     leaked both lists.  Reset per function; see [refine_binders]. *)
  binder_tys    : (string, Tir.ty) Hashtbl.t;
}

let fresh env pfx = env.ctr <- env.ctr + 1; Printf.sprintf "$%s%d" pfx env.ctr

(* One function's worth of [fresh] names.  With
   [Tir_names.fn_local_counters] off this is [f ()]: one sequence over the
   whole pass, as always.  On, every function this pass rewrites or builds
   (a user function, a [__drop$T] with its depth-taking twin, a [$clodrop$],
   an [$actordrop$]) numbers from 1, and the enclosing function's count comes
   back afterwards: [drop_fn_for] builds a child type's drop in the middle of
   its parent's, and a user function's rewrite builds the drops it calls. *)
let fn_scope (env : env) (f : unit -> 'a) : 'a =
  Tir_names.fn_counter_scope_gen
    ~get:(fun () -> env.ctr) ~set:(fun n -> env.ctr <- n) f

(* The variant's constructors, with type arguments substituted in, when [ty] is
   a type this pass may synthesize a drop for.  See the "What is deliberately
   NOT dropped" section of the module doc for each exclusion. *)
(* A type declared in a library module is registered under its qualified name
   (Yaml.YamlValue, CubeForge.Biome.Field), while a use site inside that module,
   or one that reached the type through an alias, carries the short name.
   [Repr.find_variant] is exact, so this pass found no constructors for
   essentially every library-defined type, freed each dying cell shallowly, and
   leaked the cell's children -- in cube_forge a persistent vector's trie
   nodes, a world's light fields and two field records, 2 MB a frame.

   Resolve a short name to the ONE qualified definition that ends in it, and
   only when that definition is Boxed and not a concrete niche: an unresolved
   name classifies Boxed by fallback, and a destructuring drop synthesized
   against a layout the codegen does not use is worse than the leak. Two or
   more candidates are a genuine collision and stay unresolved. *)
let find_variant_by_suffix (env : env) (name : string)
  : (string * Tir.ty list) list option =
  if String.contains name '.' then None
  else
    let suffix = "." ^ name in
    let ends_with n =
      let ln = String.length n and ls = String.length suffix in
      ln > ls && String.sub n (ln - ls) ls = suffix in
    match List.filter_map (function
        | Tir.TDVariant (n, variants) when ends_with n -> Some (n, variants)
        | _ -> None) env.type_defs with
    | [ (qualified, variants) ] ->
      let niche =
        match Kind.niche_repr_of_concrete env.k_table qualified with
        | Some (Kind.Niche _) -> true
        | _ -> false in
      if niche then None
      (* Classify by the SHORT name, never the qualified one.  The short name
         is what codegen classifies by: [emit_alloc_ctor] takes the type name
         from the "Type.Ctor" key, so a library single-field type such as
         [Bytes] ("Bytes.Bytes" -> "Bytes") misses the qualified table entry
         and is built Boxed -- a 24-byte cell holding its String, the same
         layout the C runtime builds ([compress_bytes_from_raw]) -- and
         [Llvm_case] destructures it Boxed by the same short name.  Asking
         about the qualified name instead answered [Newtype], declined the
         drop, and every dying Bytes was freed shallowly, orphaning its
         String: ~48 B per Bytes.length(Bytes.from_string(s)), and the
         steady leak of every Postgres message depot's wire layer
         encodes/decodes. *)
      else (match Kind.repr_of env.k_table (Tir.TCon (name, [])) with
            | Kind.Boxed -> Some variants
            | _ -> None)
    | _ -> None

(* A short type name that several modules declare ([Collision_set]: three
   stdlib [Value]s -- Msgpack's, Config's, DataFrame's -- plus [Level],
   [State], [Event], ...).  By design the static type stays the bare short
   name at every use site (see [Collision_set]'s module doc), so neither the
   exact lookup nor [find_variant_by_suffix] (which refuses a collision) finds
   the constructors, and every dying cell of such a type was freed shallowly:
   a dropped [Msgpack.Bin] orphaned its whole byte list, ~1 object per byte of
   every cluster message decoded (the multi-host lab's nodes grew ~400,000
   objects per session and were OOM-killed in two minutes).

   Colliding types are forced Boxed and every one of their constructors
   carries a globally unique tag, registered under its fully qualified
   [ctor_info] key ("Msgpack.Value.Bin"), which [Llvm_case] accepts as a
   branch tag as is.  So the drop of a colliding short name destructures the
   UNION of every candidate's constructors, each named by its qualified key:
   the dying cell's tag selects exactly one branch, with that candidate's
   field types.  Each candidate is substituted with [ty_args] on its own; a
   candidate that is not a plain Boxed variant, or whose type parameters do
   not line up with [ty_args], leaves the name unresolved (a shallow free is
   a leak; a destructuring drop against the wrong layout would be worse). *)
let colliding_union (env : env) (name : string) (ty_args : Tir.ty list)
  : (string * Tir.ty list) list option =
  if String.contains name '.' || not (Collision_set.is_colliding env.collision_set name)
  then None
  else
    match Hashtbl.find_opt env.collision_set name with
    | None -> None
    | Some candidates ->
      (* [`Skip] a candidate that cannot be this type: one whose constructor
         fields mention MORE type variables than [ty_args] supplies (a type
         applied to n arguments declares n parameters, and the parameters a
         field mentions are a subset of those).  A user
         `type Tree = Leaf | Node(Tree, Int, Tree)` is never a
         [Tree(Int, String)] the other way round, but a candidate with FEWER
         field-mentioned parameters may be a phantom-parameter type, so only a
         parameterless one (nothing to substitute) is taken as is. *)
      let per_candidate qualified =
        match Kind.find_variant env.k_table qualified with
        | None -> `Refuse
        | Some ctors ->
          let niche =
            match Kind.niche_repr_of_concrete env.k_table qualified with
            | Some (Kind.Niche _) -> true
            | _ -> false in
          let params = type_params_of ctors in
          let n_params = List.length params and n_args = List.length ty_args in
          if niche then `Refuse
          else if n_params > n_args then `Skip
          else if n_params <> n_args && n_params <> 0 then `Refuse
          else
            let subst = if n_params = 0 then [] else List.combine params ty_args in
            `Ctors (List.map (fun (cn, ftys) ->
                (qualified ^ "." ^ cn, List.map (apply_subst subst) ftys)) ctors)
      in
      let rec all acc = function
        | [] ->
          (match List.concat (List.rev acc) with
           | [] -> None
           | ctors -> Some ctors)
        | c :: rest ->
          (match per_candidate c with
           | `Ctors cs -> all (cs :: acc) rest
           | `Skip -> all acc rest
           | `Refuse -> None)
      in
      (* The tag only names the candidate when the constructor's key was
         qualified at the construction.  [Lower_expr] qualifies it only for the
         narrow impl-bearing collisions; any other construction keys bare
         ("Row.Row") and [Llvm_data.ctor_entry]'s suffix scan gives it the tag
         of whichever same-named type registered first.  So when two
         candidates share a constructor name, a cell built as one carries the
         other's tag (test/native/niche_ctor_ambiguity: a nested
         [Inner.Row.Row] was tagged [DataFrame.Row.Row], and the union drop
         freed its List(Int) as a List((String, Value))).  Such a shared name
         is only safe when every sharer has the same fields; otherwise stay
         shallow. *)
      let short q = match String.rindex_opt q '.' with
        | Some i -> String.sub q (i + 1) (String.length q - i - 1)
        | None -> q in
      (* A pair with the BARE-named candidate (the entry module's own type,
         key "Tree.Node") is exempt: its constructions key bare and hit their
         own [ctor_info] entry exactly, and every module declaring a type that
         a bare-named twin shadows keys its constructions module-qualified
         ([Lower_state.own_module_ctor_key]), so neither side can carry the
         other's tag. *)
      let bare_candidate q =
        match String.index_opt q '.' with
        | Some i -> not (String.contains_from q (i + 1) '.')
        | None -> true in
      let consistent ctors =
        List.for_all (fun (q, ftys) ->
            List.for_all (fun (q', ftys') ->
                not (String.equal (short q) (short q')) || ftys = ftys'
                || bare_candidate q || bare_candidate q')
              ctors) ctors in
      (match all [] (List.sort String.compare candidates) with
       | Some ctors when consistent ctors -> Some ctors
       | _ -> None)

let droppable_ctors (env : env) (ty : Tir.ty)
  : (string * Tir.ty list) list option =
  match ty with
  | Tir.TCon (name, ty_args)
    when not (Migrate_msg_pins.has_actor_msg_repr name) ->
    (* [repr_of_ty] alone is NOT enough here.  For an Option-shaped type it
       classifies from the TCon's type PARAMS, and a NON-GENERIC one
       (`type Wrap = W(String) | Z`) has none — so it falls back to Boxed:

         | Some [ (_nullary, []); (_single, [_]) ] ->
           (match params with
            | [p] when niche_payload_ok .. -> Niche ..
            | _ -> Boxed)                        <- params = [] lands here

       Codegen does not agree: it classifies such a type through
       [niche_repr_of_concrete], which exists precisely for "a NON-GENERIC
       Option-shaped ADT", and emits the niche encoding (null / non-null, no
       tag).  Under that encoding `W(x)` IS `x` — one cell, not two — so the
       drop this function would synthesize,

         case x of W(f) -> let freed = march_decrc_freed(x) in
                           case freed of True -> drop f

       releases the SAME pointer twice: once as the box, then again as the
       payload.  Measured on `type Wrap = W(String) | Z` in a 1000-iteration
       loop: 6/6 crashes, split across libsystem_malloc's freelist-corruption
       detector (SIGTRAP), this runtime's own RC-underflow guard reporting a
       garbage refcount, and SIGBUS.

       Generic Option-shaped types were never affected — `Option(String)`
       carries its payload in ty_args, so repr_of_ty sees `[p]` and correctly
       says Niche — which is why this survived: it needs a user-declared
       non-generic one.

       Consult BOTH predicates and decline if EITHER says the payload shares
       the box's storage. *)
    let concrete_niche =
      match ty with
      | Tir.TCon (n, []) ->
        (match Kind.niche_repr_of_concrete env.k_table n with
         | Some (Kind.Niche _) -> true
         | _ -> false)
      | _ -> false
    in
    if concrete_niche then None else
    (match Kind.repr_of env.k_table ty with
     (* A short name several modules declare names ALL of their values, so its
        drop must take every candidate's constructors, even when one candidate
        answers the exact lookup: the entry module's own types are registered
        under the bare name, so a user [type Value] made [Value] resolve to it
        alone, and a dropped [Msgpack.Value] reached the drop's [unreachable]
        default (SIGSEGV, compiled only;
        specs/progress/2026-10-06-local-type-named-like-stdlib-value.md).  When
        the union is refused (candidates whose type arities or same-named
        constructors' fields differ, e.g. a user [type Tree = Leaf | Node(..)]
        beside [OrderedMap.Tree(k, v)]), the drop falls back to the exact
        lookup it used before the union existed: going shallow there leaked
        every such tree (test/native/aggregate_drop_erased_fields). *)
     | Kind.Boxed ->
       let union () =
         if not (String.contains name '.') && Collision_set.is_colliding env.collision_set name
         then colliding_union env name ty_args else None in
       let exact () =
         match (match Kind.find_variant env.k_table name with
                | Some _ as found -> found
                | None -> find_variant_by_suffix env name) with
         | Some ctors ->
           let params = type_params_of ctors in
           let subst =
             if List.length params = List.length ty_args
             then List.combine params ty_args else []
           in
           Some (List.map (fun (cn, ftys) ->
               (cn, List.map (apply_subst subst) ftys)) ctors)
         | None -> None
       in
       (match union () with
        | Some _ as u -> u
        | None ->
          (match exact () with
           | Some _ as e -> e
           | None -> colliding_union env name ty_args))
     (* Unboxed: an inline struct of scalars.  No cell to free and no heap
        field to recurse into, so there is nothing for a [__drop$T] helper to
        do — the same answer as the erased reprs, for a different reason. *)
     | Kind.Newtype _ | Kind.Niche _ | Kind.Unboxed _ -> None)
  | _ -> None

(** The constructors of the variant named [name], resolved exactly or by
    suffix (see [find_variant_by_suffix]). *)
let variant_ctors (env : env) (name : string)
  : (string * Tir.ty list) list option =
  (* NOT the collision union of [colliding_union]: this feeds the niche path
     ([erased_payload]), which would pick one candidate's constructor for a
     value whose real type it cannot tell, and treat a newtype or a box with
     the wrong layout (test/native/niche_ctor_ambiguity crashed that way).
     Only [droppable_ctors], behind its Boxed check, may use the union. *)
  match Kind.find_variant env.k_table name with
  | Some _ as found -> found
  | None -> find_variant_by_suffix env name

(** See [Kind.record_fields_short]. *)
let record_fields_by_suffix = Kind.record_fields_short

(** The (accessor, type) pairs of a record or tuple, in layout order, or
    [None] for any other type.  Records are keyed by field name and sorted, as
    [TRecord] itself is and as [Llvm_emit_data.emit_record] lays them out;
    tuples are keyed by the [$fvN] accessor that tuple destructuring lowers to.
    These are the aggregates that own their fields and are read exclusively
    through [EField] — see [build_aggregate_drop_fn]. *)
let aggregate_fields (k_table : Kind.table) (ty : Tir.ty)
  : (string * Tir.ty) list option =
  match ty with
  | Tir.TRecord fs ->
    Some (List.sort (fun (a, _) (b, _) -> String.compare a b) fs)
  | Tir.TTuple ts -> Some (List.mapi (fun i t -> (Tir_names.fv_field i, t)) ts)
  (* A nominal record ([type Pair = { a : String, b : String }], an actor's
     [Name_State]) owns its fields exactly as a [TRecord] does.  Perceus now
     drops such a value at scope end ([Perceus_core.is_aggregate_ty]); without
     this arm that drop stayed shallow and orphaned every heap field. *)
  | Tir.TCon (n, []) ->
    Option.map (List.sort (fun (a, _) (b, _) -> String.compare a b))
      (match Kind.record_fields k_table n with
       | Some _ as found -> found
       | None -> record_fields_by_suffix k_table n)
  | _ -> None

(** True when a value of [ty] may NOT be a heap pointer at runtime: a niche
    [None] is the raw word 0, and a newtype over a scalar is a tagged integer.

    Such a value must never be handed to a synthesized deep drop.  Those
    functions gate their children on [march_decrc_freed], which returns
    "freed" (1) for anything that is not a heap pointer — so the children
    branch fires and dereferences the word.  Observed as an EXC_BAD_ACCESS at
    address 0x8 (the tag slot) inside __drop$R3_... for
    test/native/ffi_codec2.march, whose `flag : Option(Unit)` field is a niche
    None built on the C side.

    Falling back to a bare [EDecRC] for these is safe — [march_decrc] is
    IS_HEAP_PTR-guarded, so it is a no-op on a non-heap word and an ordinary
    release otherwise.  It is also shallow, so a niche-typed field's own heap
    children are not reclaimed by this path; that is the conservative
    direction (leak, never crash) and it is the same treatment such a field
    got before aggregates were dropped at all. *)
let may_be_non_heap (env : env) (ty : Tir.ty) : bool =
  match ty with
  | Tir.TCon (name, _) ->
    (match Kind.repr_of env.k_table ty with
     (* Unboxed: a scalar-only variant packed into a word -- never a heap
        pointer, so it belongs here too. *)
     | Kind.Niche _ | Kind.Newtype _ | Kind.Unboxed _ -> true
     | Kind.Boxed ->
       (* repr_of_ty answers Boxed for an Option-shaped type reached without
          type params; niche_repr_of_concrete is the predicate codegen uses
          there.  Same split that caused the double release fixed above. *)
       (match Kind.niche_repr_of_concrete env.k_table name with
        | Some (Kind.Niche _) -> true
        | _ -> false))
  | _ -> false

(** Slot indices of constructor [cname] of [ty] (field types [ftys], type
    arguments substituted) that hold a BOXED Float: a field DECLARED as a type
    parameter and instantiated at [Float].  The slot is uniform ([ptr]), so
    the Float there is a [march_alloc_float] cell the constructor owns; a
    field declared [Float] outright is a raw [double] in its slot and owns
    nothing.  [Llvm_case] binds such a field as a COPY of the double (so the
    binder aliases nothing) and releases the box only on its own
    destructuring path; a synthesized drop goes through [march_decrc_freed]
    instead and has to release the box itself, from the raw slot word. *)
let boxed_float_slots (env : env) (ty : Tir.ty) (cname : string)
    (ftys : Tir.ty list) : int list =
  match ty with
  | Tir.TCon (name, _) ->
    (* The declared field types of [cname].  A colliding type's drop branches
       come from [colliding_union], whose constructor names are QUALIFIED by
       their candidate type ("Map.HEntry.HLeaf"); those are looked up in that
       candidate, since a bare-name lookup in [name] misses them -- which left
       the Float key box of every [Map(Float, v)] leaf unreleased. *)
    let decl =
      match Option.bind (variant_ctors env name) (List.assoc_opt cname) with
      | Some _ as d -> d
      | None ->
        (match String.rindex_opt cname '.' with
         | Some i ->
           let q = String.sub cname 0 i in
           let cn = String.sub cname (i + 1) (String.length cname - i - 1) in
           Option.bind (Kind.find_variant env.k_table q) (List.assoc_opt cn)
         | None -> None)
    in
    (match decl with
     | Some decl when List.length decl = List.length ftys ->
       List.concat (List.mapi (fun i (d, f) ->
           match d, f with
           | Tir.TVar _, Tir.TFloat -> [i]
           | _ -> []) (List.combine decl ftys))
     | _ -> [])
  | _ -> []

(** For a value of payload-sharing representation (niche: [Some(x)] IS [x],
    [None] is the raw word 0; newtype: [W(x)] IS [x]), the payload it may be,
    when that payload owns heap memory: the constructor to match for a niche
    (the match is the null test), or just the payload type for a newtype.
    [None] when the payload is a scalar, so a bare [EDecRC] (a no-op on a
    non-heap word) is the whole release. *)
let erased_payload (env : env) (ty : Tir.ty)
  : [ `Niche of string * Tir.ty | `Newtype of Tir.ty ] option =
  let repr = match ty with
    | Tir.TCon (n, []) ->
      (match Kind.niche_repr_of_concrete env.k_table n with
       | Some r -> r
       | None -> Kind.repr_of env.k_table ty)
    | _ -> Kind.repr_of env.k_table ty
  in
  match ty, repr with
  | _, Kind.Newtype p when Kind.needs_rc_of env.k_table p -> Some (`Newtype p)
  | Tir.TCon (name, _), Kind.Niche { payload; _ }
    when Kind.needs_rc_of env.k_table payload ->
    (match variant_ctors env name with
     | Some ctors ->
       (match List.find_opt (fun (_, fs) -> List.length fs = 1) ctors with
        | Some (cname, _) -> Some (`Niche (cname, payload))
        | None -> None)
     | None -> None)
  | _ -> None

(* The types a value of [ty] directly holds, by the same layout decisions
   [drop_fn_for] makes (aggregate fields, a niche or newtype payload, a
   variant's constructor fields).  Type variables hold nothing this pass
   drops. *)
let child_types (env : env) (ty : Tir.ty) : Tir.ty list =
  let tys =
    match aggregate_fields env.k_table ty with
    | Some fields -> List.map snd fields
    | None ->
      match (if may_be_non_heap env ty then erased_payload env ty else None) with
      | Some (`Niche (_, pty)) | Some (`Newtype pty) -> [pty]
      | None ->
        match droppable_ctors env ty with
        | Some ctors -> List.concat_map snd ctors
        | None -> []
  in
  List.filter (function Tir.TVar _ -> false | _ -> true) tys

(* Can a value of [src] hold, at any depth, a value of the type keyed
   [target] ([mangle])?  When the child a drop function releases can, the
   child's drop can call back into the parent's, so nested VALUES nest those
   calls: one C frame per level, a JSON document 5,000 arrays deep enough to
   overflow a debug build's green-thread stack. *)
let type_reaches (env : env) (src : Tir.ty) (target : string) : bool =
  let seen = Hashtbl.create 8 in
  let rec go ty =
    let key = mangle ty in
    if key = target then true
    else if Hashtbl.mem seen key then false
    else begin
      Hashtbl.replace seen key ();
      List.exists go (child_types env ty)
    end
  in
  go src

(* Can a value of [ty] hold, below it, another value of [ty]?  Those are the
   types whose drop functions can nest calls once per level of the VALUE. *)
let self_reaching (env : env) (ty : Tir.ty) : bool =
  let key = mangle ty in
  List.exists (fun c -> type_reaches env c key) (child_types env ty)

(* For each shape [ty]'s drop function can take (each constructor, or the
   one aggregate or payload), the types it releases, in the order the drop
   function releases them: the same filters and order as
   [build_aggregate_drop_fn] and [build_drop_fn] ([Ptr(Unit)] stands for a
   boxed Float slot).  The last of each list is the tail call. *)
let release_order (env : env) (ty : Tir.ty) : Tir.ty list list =
  let rc t = Kind.needs_rc_of env.k_table t in
  match aggregate_fields env.k_table ty with
  | Some fields ->
    [ List.concat (List.map (fun (_, fty) ->
          if rc fty then [fty]
          else if (match ty, fty with Tir.TTuple _, Tir.TFloat -> true | _ -> false)
          then [Tir.TPtr Tir.TUnit]  (* [tuple_boxed_float] *)
          else []) fields) ]
  | None ->
    match (if may_be_non_heap env ty then erased_payload env ty else None) with
    | Some (`Niche (_, pty)) | Some (`Newtype pty) -> [ [pty] ]
    | None ->
      match droppable_ctors env ty with
      | Some ctors ->
        List.map (fun (cname, ftys) ->
            List.filter rc ftys
            @ List.map (fun _ -> Tir.TPtr Tir.TUnit)
                (boxed_float_slots env ty cname ftys)) ctors
      | None -> []

(* Does freeing a [ty] nest calls, one per level of the value?  Only when a
   drop function on [ty]'s cycle of types (every type [ty] can hold that can
   hold [ty] again) releases a type on that cycle in some position other
   than the last.  A list's cycle is its own tail, always released last, so
   List(String) needs nothing; List(JsonValue) releases a JsonValue first,
   and JsonValue -> List(JsonValue) -> JsonValue is a cycle.  The answer is
   the same for every type on a cycle, so they all agree on whether to take
   a depth. *)
let needs_depth (env : env) (ty : Tir.ty) : bool =
  let key = mangle ty in
  if not (self_reaching env ty) then false
  else begin
    let seen = Hashtbl.create 8 in
    let members = ref [] in
    let rec collect t =
      let k = mangle t in
      if not (Hashtbl.mem seen k) then begin
        Hashtbl.replace seen k ();
        if k = key || type_reaches env t key then members := t :: !members;
        List.iter collect (child_types env t)
      end
    in
    collect ty;
    let on_cycle t = mangle t = key || type_reaches env t key in
    List.exists (fun m ->
        List.exists (fun order ->
            let rec non_last = function
              | [] | [_] -> false
              | t :: rest -> on_cycle t || non_last rest
            in
            non_last order)
          (release_order env m))
      !members
  end

(* How many nested child drops run as ordinary calls before the rest go
   through [march_drop_nested].  Each level is a frame or two of a drop
   function; 128 of them fit any green-thread stack in any build mode. *)
let nest_depth_limit = 128

(* Every op of a drop function but the last is an ordinary call; the last is
   a tail call, which llvm_tco turns into a loop.  When a child's type leads
   back to [parent]'s, its drop can call [parent]'s again, so nested values
   would nest calls: one frame per level, a JSON document 5,000 arrays deep
   enough to overflow a debug build's green-thread stack.

   Such a parent's drop is [__dropd$P(x, d)] ([d] is [depth]), and its ops on
   such a child become:

   - not last: [if d < limit then __dropd$C(c, d + 1)
                else march_drop_nested(c, __drop$C)], the runtime's queue
     (runtime/march_runtime.c) taking over past the limit;
   - last: [__dropd$C(c, d)], still a tail call, at the same depth.

   Every other op is left alone: it cannot nest.  Walks into the niche and
   newtype wrappers [drop_op] builds around a payload's drop. *)
let rec nest_op (env : env) (parent : string) (depth : Tir.var) ~(last : bool)
    (op : Tir.expr) : Tir.expr =
  match op with
  | Tir.EApp (f, [ (Tir.AVar child) ])
    when Tir_names.is_drop_fn f.Tir.v_name
         && Hashtbl.mem env.dnames (mangle child.Tir.v_ty)
         && type_reaches env child.Tir.v_ty parent ->
    let dfn = { Tir.v_name = Hashtbl.find env.dnames (mangle child.Tir.v_ty);
                v_ty = Tir.TFn ([child.Tir.v_ty; Tir.TInt], Tir.TUnit);
                v_lin = Tir.Unr } in
    if last then Tir.EApp (dfn, [Tir.AVar child; Tir.AVar depth])
    else begin
      let int_op name ret =
        { Tir.v_name = name; v_ty = Tir.TFn ([Tir.TInt; Tir.TInt], ret);
          v_lin = Tir.Unr } in
      let below = { Tir.v_name = fresh env "dnest"; v_ty = Tir.TBool; v_lin = Tir.Unr } in
      let deeper = { Tir.v_name = fresh env "ddepth"; v_ty = Tir.TInt; v_lin = Tir.Unr } in
      let nested =
        { Tir.v_name = "march_drop_nested";
          v_ty = Tir.TFn ([child.Tir.v_ty; f.Tir.v_ty], Tir.TUnit);
          v_lin = Tir.Unr } in
      Tir.ELet (below,
        Tir.EApp (int_op "<" Tir.TBool,
          [Tir.AVar depth; Tir.ALit (March_ast.Ast.LitInt nest_depth_limit)]),
        Tir.ECase (Tir.AVar below,
          [ { Tir.br_tag = "True"; br_vars = [];
              br_body =
                Tir.ELet (deeper,
                  Tir.EApp (int_op "+" Tir.TInt,
                    [Tir.AVar depth; Tir.ALit (March_ast.Ast.LitInt 1)]),
                  Tir.EApp (dfn, [Tir.AVar child; Tir.AVar deeper])) } ],
          Some (Tir.EApp (nested, [Tir.AVar child; Tir.AVar f]))))
    end
  | Tir.ECase (a, brs, d) ->
    Tir.ECase (a,
      List.map (fun br ->
          { br with Tir.br_body = nest_op env parent depth ~last br.Tir.br_body }) brs,
      Option.map (nest_op env parent depth ~last) d)
  | Tir.ELet (v, rhs, body) -> Tir.ELet (v, rhs, nest_op env parent depth ~last body)
  | _ -> op

(* [ops] in order, through [nest_op].  [depth] is [None] for a type that
   cannot hold itself: none of its children leads back to it, so there is
   nothing to rewrite. *)
let nest_ops (env : env) (parent_ty : Tir.ty) (depth : Tir.var option)
    (ops : Tir.expr list) : Tir.expr list =
  match depth with
  | None -> ops
  | Some d ->
    let parent = mangle parent_ty in
    let rec go = function
      | [] -> []
      | [last] -> [nest_op env parent d ~last:true last]
      | op :: rest -> nest_op env parent d ~last:false op :: go rest
    in
    go ops

(* The function(s) for [ty]'s drop, given its parameter [x], the depth
   parameter [depth] when [ty] needs one, and the body.  Without
   [depth]: [__drop$T(x) = body].  With it: [__dropd$T(x, depth) = body] and
   [__drop$T(x) = __dropd$T(x, 0)], so every existing caller keeps calling
   [__drop$T]. *)
let finish_drop_fn (env : env) (fname : string) (ty : Tir.ty) (x : Tir.var)
    (depth : Tir.var option) (body : Tir.expr) : Tir.fn_def list =
  (* A type's drop comes from where the types it names are declared (the
     unit partition reads this; [Provenance.origin_resolver]). *)
  let noted (fns : Tir.fn_def list) =
    List.iter (fun (fd : Tir.fn_def) ->
        Provenance.note_glue fd.Tir.fn_name (Provenance.Glue_of_types [ty])) fns;
    fns in
  noted @@
  match depth with
  | None ->
    [ { Tir.fn_name = fname; fn_params = [x]; fn_ret_ty = Tir.TUnit;
        fn_body = body; fn_kind = Tir.FnNormal } ]
  | Some d ->
    let dname = Hashtbl.find env.dnames (mangle ty) in
    let x0 = { Tir.v_name = fresh env "dx"; v_ty = ty; v_lin = Tir.Unr } in
    let dfn = { Tir.v_name = dname; v_ty = Tir.TFn ([ty; Tir.TInt], Tir.TUnit);
                v_lin = Tir.Unr } in
    [ { Tir.fn_name = dname; fn_params = [x; d]; fn_ret_ty = Tir.TUnit;
        fn_body = body; fn_kind = Tir.FnNormal };
      { Tir.fn_name = fname; fn_params = [x0]; fn_ret_ty = Tir.TUnit;
        fn_body = Tir.EApp (dfn, [Tir.AVar x0; Tir.ALit (March_ast.Ast.LitInt 0)]);
        fn_kind = Tir.FnNormal } ]

(* Register [ty]'s depth-taking drop when it needs one, and return its
   depth parameter.  Must run BEFORE the body is built: building it builds
   the children's drops, and a child that leads back here looks this up. *)
let depth_param (env : env) (ty : Tir.ty) : Tir.var option =
  if needs_depth env ty then begin
    let key = mangle ty in
    Hashtbl.replace env.dnames key (Tir_names.drop_depth_fn_prefix ^ key);
    Some { Tir.v_name = fresh env "ddepth"; v_ty = Tir.TInt; v_lin = Tir.Unr }
  end else None

(** The synthesized drop function for [ty], or [None] if a bare [EDecRC] on
    [ty] is already correct (no heap children to release). *)
let rec drop_fn_for (env : env) (ty : Tir.ty) : string option =
  match ty with
  (* Erased, niche-encoded: see [drop_op]'s [Option('a)] arm. *)
  | Tir.TCon ("Option", [ Tir.TVar _ ]) -> None
  | _ ->
  let key = mangle ty in
  match Hashtbl.find_opt env.names key with
  | Some "" -> None            (* memoized negative *)
  | Some fname -> Some fname
  | None ->
    match aggregate_fields env.k_table ty with
    | Some fields ->
      (* Records and tuples: one implicit "constructor" over the fields, and no
         ECase to destructure it -- see [build_aggregate_drop_fn].  Without
         this branch a bare [EDecRC] on an aggregate stayed SHALLOW
         (march_decrc_local frees the cell and decrements nothing), so every
         heap value the aggregate owned was orphaned: a
         { n : Int, s : String } rebuilt 200k times leaked ~200k strings on
         top of ~200k cells. *)
      let owns_heap_child =
        List.exists (fun (_, fty) -> Kind.needs_rc_of env.k_table fty) fields
        || List.exists (fun (_, fty) -> tuple_boxed_float ty fty) fields
      in
      if not owns_heap_child then begin
        Hashtbl.replace env.names key ""; None
      end else begin
        let fname = Tir_names.drop_fn_prefix ^ key in
        Hashtbl.replace env.names key fname;
        fn_scope env (fun () ->
            let depth = depth_param env ty in
            let fns = build_aggregate_drop_fn env fname ty depth fields in
            env.fns <- fns @ env.fns);
        Some fname
      end
    | None ->
    match (if may_be_non_heap env ty then erased_payload env ty else None) with
    | Some _ ->
      (* A niche or newtype value released DIRECTLY ([dec_rc o] on an
         [Option(Bytes)]), not as a field: [drop_op]'s payload-sharing arm is
         reached only from a parent's drop, so this bare release stayed
         shallow and orphaned the payload's children -- the String inside every
         dropped [Option(Bytes)], e.g. each NULL-able cell of a Postgres DataRow
         depot decodes.  Wrap [drop_op]'s null-tested payload release in a
         function so [rewrite_dec] can route the release through it. *)
      let fname = Tir_names.drop_fn_prefix ^ key in
      Hashtbl.replace env.names key fname;
      fn_scope env (fun () ->
          let depth = depth_param env ty in
          let x = { Tir.v_name = fresh env "dx"; v_ty = ty; v_lin = Tir.Unr } in
          let body =
            match nest_ops env ty depth [drop_op env x] with
            | [b] -> b
            | _ -> assert false in
          let fns = finish_drop_fn env fname ty x depth body in
          env.fns <- fns @ env.fns);
      Some fname
    | None ->
    match droppable_ctors env ty with
    | None -> Hashtbl.replace env.names key ""; None
    | Some ctors ->
      let owns_heap_child =
        List.exists (fun (cname, ftys) ->
            List.exists (fun fty -> Kind.needs_rc_of env.k_table fty) ftys
            || boxed_float_slots env ty cname ftys <> [])
          ctors
      in
      if not owns_heap_child then begin
        Hashtbl.replace env.names key ""; None
      end else begin
        let fname = Tir_names.drop_fn_prefix ^ key in
        (* Register before building the body: Cons's tail field is this very
           type, and its drop call must resolve to this name. *)
        Hashtbl.replace env.names key fname;
        (* Bind the result FIRST.  [build_drop_fn] recurses into field types
           and appends THEIR drop functions to [env.fns]; writing
           [env.fns <- build_drop_fn … :: env.fns] would read [env.fns]
           before that recursion runs (OCaml evaluates constructor arguments
           right-to-left) and then overwrite it, silently discarding every
           nested drop function — emitting calls to definitions that were
           never kept, which the linker catches as an undefined
           [___drop$Inner]. *)
        fn_scope env (fun () ->
            let depth = depth_param env ty in
            let fns = build_drop_fn env fname ty depth ctors in
            env.fns <- fns @ env.fns);
        Some fname
      end

and build_aggregate_drop_fn env fname ty (depth : Tir.var option)
    (fields : (string * Tir.ty) list) : Tir.fn_def list =
  (* The release comes FIRST and the field loads sit behind it, on the path
     where it was the last reference:

       fn __drop$R(x) = let last = march_decrc_last(x) in
                        case last of
                          True -> let f1 = x.a in let f2 = x.b in
                                  march_free_last(x); drop f1; drop f2
                          _    -> ()

     [march_decrc_last] reports the last reference WITHOUT freeing the cell,
     so on that path this function is the cell's sole owner (the count is zero
     and no other thread holds a reference to take a new one from): it loads
     the owning fields, frees the shell with [march_free_last], and only then
     releases the children.  The free is shallow and does not disturb them, so
     the loaded references stay valid; freeing before the child drops keeps
     the last of those in tail position.

     A SHARED release therefore reads nothing but the header.  This function
     used to mirror [build_drop_fn] (load every field, then
     [march_decrc_freed], which frees the shell itself and so forces the loads
     ahead of it): a 105-field record with 75 heap fields paid 75 loads and
     spills on every shared release, a third of the main thread's samples in
     the program that showed it
     (specs/progress/2026-11-17-wide-record-shared-drop-fast-path.md).  The
     last-reference guard is still what keeps a shared aggregate from having
     its children released out from under the surviving reference.  An
     immortal or non-heap [x] answers "not last", so nothing is read. *)
  let x = { Tir.v_name = fresh env "dx"; v_ty = ty; v_lin = Tir.Unr } in
  let unit_expr = Tir.ETuple [] in
  (* One binder per field that owns something: a heap field by its accessor,
     and a tuple's Float by its raw slot word (the accessor is the same
     [$fvN]; the binder's [Ptr] type is what keeps the load from unboxing).
     [drop_op] on a [Ptr(Unit)] binder is a bare [EDecRC]: the float box has
     no children. *)
  let binders =
    List.concat (List.mapi (fun i (accessor, fty) ->
        if Kind.needs_rc_of env.k_table fty then
          [ (accessor, { Tir.v_name = fresh env "df"; v_ty = fty; v_lin = Tir.Unr }) ]
        else if tuple_boxed_float ty fty then
          [ (Tir_names.fv_field i,
             { Tir.v_name = fresh env "db"; v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr }) ]
        else []) fields)
  in
  let ops = nest_ops env ty depth (List.map (fun (_, v) -> drop_op env v) binders) in
  let rec chain = function
    | [] -> unit_expr
    | [last] -> last
    | op :: rest -> Tir.ESeq (op, chain rest)
  in
  let last = { Tir.v_name = fresh env "dlast"; v_ty = Tir.TBool;
               v_lin = Tir.Unr } in
  let decrc_last =
    { Tir.v_name = "march_decrc_last";
      v_ty = Tir.TFn ([ty], Tir.TBool); v_lin = Tir.Unr } in
  let free_last =
    { Tir.v_name = "march_free_last";
      v_ty = Tir.TFn ([ty], Tir.TUnit); v_lin = Tir.Unr } in
  let owned =
    List.fold_right (fun (accessor, v) acc ->
        Tir.ELet (v, Tir.EField (Tir.AVar x, accessor), acc))
      binders
      (Tir.ESeq (Tir.EApp (free_last, [Tir.AVar x]), chain ops))
  in
  let body =
    Tir.ELet (last, Tir.EApp (decrc_last, [Tir.AVar x]),
      Tir.ECase (Tir.AVar last,
        [ { Tir.br_tag = "True"; br_vars = []; br_body = owned } ],
        Some unit_expr))
  in
  finish_drop_fn env fname ty x depth body

and build_drop_fn env fname ty (depth : Tir.var option) ctors : Tir.fn_def list =
  let x = { Tir.v_name = fresh env "dx"; v_ty = ty; v_lin = Tir.Unr } in
  let unit_expr = Tir.ETuple [] in
  let branches =
    List.map (fun (cname, ftys) ->
        let vars =
          List.map (fun fty ->
              { Tir.v_name = fresh env "df"; v_ty = fty; v_lin = Tir.Unr }) ftys
        in
        (* One drop op per field that actually needs releasing, plus one per
           boxed Float slot ([boxed_float_slots]), read as the raw slot word
           before the cell goes. *)
        let boxes =
          List.map (fun i ->
              (i, { Tir.v_name = fresh env "db"; v_ty = Tir.TPtr Tir.TUnit;
                    v_lin = Tir.Unr }))
            (boxed_float_slots env ty cname ftys)
        in
        let ops =
          List.filter_map (fun v ->
              if not (Kind.needs_rc_of env.k_table v.Tir.v_ty) then None
              else Some (drop_op env v))
            vars
          @ List.map (fun (_, b) -> Tir.EDecRC (Tir.AVar b)) boxes
          |> nest_ops env ty depth
        in
        let body =
          match ops with
          | [] ->
            (* No heap children: releasing the box is the whole drop. *)
            Tir.EDecRC (Tir.AVar x)
          | _ ->
            (* Release the box and branch on whether that actually freed it.
               Descending unconditionally would be quadratic: dropping a
               SHARED cell must stop at the box, because the children are
               still owned by whoever holds the surviving reference.  Only
               when this was the last reference do we own — and must release
               — what the box pointed at.

               The branch reads the fields loaded at branch ENTRY, i.e.
               before the box is freed; the freed box's children are
               untouched by [free] (it is a shallow free), so those
               references stay valid for the drops below.

               The last drop is left in TAIL position, so a spine drop
               ([Cons]'s tail field, same type) is a self-tail-call that
               llvm_tco turns into a loop — no C-stack recursion per cell. *)
            let rec chain = function
              | [] -> unit_expr
              | [last] -> last
              | op :: rest -> Tir.ESeq (op, chain rest)
            in
            let freed = { Tir.v_name = fresh env "dfree"; v_ty = Tir.TBool;
                          v_lin = Tir.Unr } in
            let decrc_freed =
              { Tir.v_name = "march_decrc_freed";
                v_ty = Tir.TFn ([ty], Tir.TBool); v_lin = Tir.Unr } in
            List.fold_right (fun (i, b) acc ->
                Tir.ELet (b, Tir.EField (Tir.AVar x, Tir_names.fv_field i), acc))
              boxes
              (Tir.ELet (freed, Tir.EApp (decrc_freed, [Tir.AVar x]),
                Tir.ECase (Tir.AVar freed,
                  [ { Tir.br_tag = "True"; br_vars = []; br_body = chain ops } ],
                  Some unit_expr)))
        in
        { Tir.br_tag = cname; br_vars = vars; br_body = body })
      ctors
  in
  finish_drop_fn env fname ty x depth (Tir.ECase (Tir.AVar x, branches, None))

(** The release of one owned child [v] of a dying cell.

    - An erased ([TVar]) child: a bare [EDecRC].  The slot holds a uniform
      value — tagged scalar, Float box or heap pointer — and [march_decrc] is
      IS_HEAP_PTR-guarded, so this is a no-op on a scalar, frees a Float box,
      and releases a heap child SHALLOWLY (its own children stay with whoever
      else holds it, or leak: the conservative direction).  It used to be
      skipped entirely, together with every field whose type merely MENTIONED
      a type variable, so a tuple destructured inside a polymorphic local
      closure released nothing it held (specs/progress/2026-10-01-polymorphic-
      local-closure-aggregate-drop.md).  A type that mentions a variable but
      has a layout of its own ([List('_)], [('_, Int)]) gets its own drop,
      exactly as its concrete instances do: the spine is known even when the
      elements are not.
    - A payload-sharing child (niche [Option(T)], newtype [W(T)]): its heap
      payload, released through the payload's own drop behind the null test
      a niche needs ([erased_payload]).  A bare [EDecRC] here was shallow —
      a dying tuple holding [Some(tree)] freed the tree's root cell and
      leaked everything under it (specs/progress/2026-10-01-niche-option-
      field-shallow-drop.md).  Any other may-be-non-heap value (unboxed
      aggregate, scalar payload) keeps the bare [EDecRC].
    - Otherwise the child's synthesized drop, or [EDecRC] when it has none. *)
and drop_op (env : env) (v : Tir.var) : Tir.expr =
  let unit_expr = Tir.ETuple [] in
  match v.Tir.v_ty with
  | Tir.TVar _ -> Tir.EDecRC (Tir.AVar v)
  (* An Option whose payload type was never pinned ([record_get(r, "y")] with
     nothing constraining it) comes from an erased runtime read, which encodes
     it as a niche: [Some(x)] is [x] itself, [None] is null
     (march_record_get's 'g' kind).  The synthesized drop for [Option('a)]
     assumes a boxed [Some] cell, so it freed [x] as the cell and then released
     [x] again as its payload: a use-after-free in
     test/native/record_erased_field_repr under ASAN
     (specs/progress/2026-10-06-record-get-erased-option-drop.md).  A plain
     release is right for the niche ([x] released, null ignored), and for a
     boxed cell it frees the cell and leaks the payload: never a double
     release. *)
  | Tir.TCon ("Option", [ Tir.TVar _ ]) -> Tir.EDecRC (Tir.AVar v)
  | ty when may_be_non_heap env ty ->
    (match erased_payload env ty with
     | Some (`Niche (cname, pty)) ->
       let p = { Tir.v_name = fresh env "dp"; v_ty = pty; v_lin = Tir.Unr } in
       Tir.ECase (Tir.AVar v,
         [ { Tir.br_tag = cname; br_vars = [p]; br_body = drop_op env p } ],
         Some unit_expr)
     | Some (`Newtype pty) ->
       let p = { Tir.v_name = fresh env "dp"; v_ty = pty; v_lin = Tir.Unr } in
       Tir.ELet (p, Tir.EAtom (Tir.AVar v), drop_op env p)
     | None ->
       (* A niche-CAPABLE declaration whose CONCRETE instantiation is Boxed:
          [Option(Float)] -- 0.0 bitcasts to the None niche, so the Some side
          is encoded as a BOXED cell holding a march_alloc_float box
          ([Kind.repr_of] says Boxed) while [may_be_non_heap], decided from
          the declaration's [TVar] payload, says niche.  A bare [EDecRC] here
          was shallow: it freed the Some cell and orphaned its float box (a
          record member [{ o : Option(Float) }] leaked one box per drop).
          Route [Option(Float)] through the synthesized Boxed-convention drop
          ([__drop$Option_Float]).  ONLY Option(Float): [Option(Unit)] is a
          genuine niche whose None is the raw word 0 (built on the C side in
          test/native/ffi_codec2), and a deep drop would dereference it. *)
       (match ty, (match ty with Tir.TCon (_, [Tir.TFloat]) -> drop_fn_for env ty | _ -> None) with
        | _, Some callee ->
          let f = { Tir.v_name = callee;
                    v_ty = Tir.TFn ([ty], Tir.TUnit);
                    v_lin = Tir.Unr } in
          Tir.EApp (f, [Tir.AVar v])
        | _, None -> Tir.EDecRC (Tir.AVar v)))
  | ty ->
    (match drop_fn_for env ty with
     | Some callee ->
       let f = { Tir.v_name = callee;
                 v_ty = Tir.TFn ([ty], Tir.TUnit);
                 v_lin = Tir.Unr } in
       Tir.EApp (f, [Tir.AVar v])
     | None -> Tir.EDecRC (Tir.AVar v))

(** A tuple stores a [Float] field BOXED — [ETuple] coerces every field to the
    uniform [ptr] slot, boxing a double — whereas a record ([ERecord]) stores
    a declared [Float] as a raw [double] ([Llvm_ctx.llvm_field_ty]).  So only
    a tuple's Float is a cell the aggregate owns and its drop must release
    (specs/progress/2026-10-01-aggregate-drop-skips-boxed-float-field.md). *)
and tuple_boxed_float (ty : Tir.ty) (fty : Tir.ty) : bool =
  match ty, fty with
  | Tir.TTuple _, Tir.TFloat -> true
  | _ -> false

(* ── In-place record update ────────────────────────────────────────────── *)

(** The function that updates [fields] of a dying record of type [ty] in
    place, or [None] when that is not done for this type:

      fn __upd$R$$f$g(b, v1, v2) =
        let u = __rc_is_unique(b) in
        case u of
          True -> let o1 = b.f in let o2 = b.g in
                  __record_store(b, "f", v1); __record_store(b, "g", v2);
                  drop o1; drop o2; b
          _    -> let r = { b with f = v1, g = v2 } in drop b; r

    An [EUpdate] borrows its base: it copies every kept field, with a
    reference taken for each heap one, and the release of the base that
    follows gives them all back and frees the cell.  When the base was not
    shared, all of that cancels out except the updated fields.

    [update_base_prefix] says why the parameter's name is reserved.  A field
    whose slot does not hold its value directly (an unboxed aggregate is boxed
    there) or whose representation is not known (a type variable) is left to
    the copy, as is a value whose type is not exactly the field's. *)
let update_fn_for (env : env) (ty : Tir.ty) (fields : (string * Tir.atom) list)
  : Tir.var option =
  let known = match ty with
    | Tir.TTuple _ -> None
    | _ -> aggregate_fields env.k_table ty in
  match known with
  | None -> None
  | Some all ->
    let plain fty = match fty with
      | Tir.TVar _ -> false
      | Tir.TCon (n, _) -> Kind.unboxed_of_type_name env.k_table n = None
      | _ -> true in
    let field_ty (n, a) =
      match List.assoc_opt n all with
      | Some fty when plain fty
                   && String.equal (mangle fty) (mangle (Tir_names.atom_ty a)) -> Some fty
      | _ -> None in
    let tys = List.map field_ty fields in
    if fields = [] || List.mem None tys then None
    else begin
      let tys = List.map Option.get tys in
      let names = List.map fst fields in
      let fname = Printf.sprintf "%s%s$$%s" Tir_names.update_fn_prefix (mangle ty)
          (String.concat "$" names) in
      if not (Hashtbl.mem env.updates fname) then begin
        Hashtbl.replace env.updates fname ();
        fn_scope env @@ fun () ->
        let var hint v_ty = { Tir.v_name = fresh env hint; v_ty; v_lin = Tir.Unr } in
        let op name args ret =
          Tir.EApp ({ Tir.v_name = name;
                      v_ty = Tir.TFn (List.map Tir_names.atom_ty args, ret);
                      v_lin = Tir.Unr }, args) in
        let b = var "updbase" ty in
        let vals = List.map (var "updv") tys in
        let olds = List.filter_map (fun (n, fty) ->
            if Kind.needs_rc_of env.k_table fty then Some (n, var "updo" fty) else None)
            (List.combine names tys) in
        let seq = List.fold_right (fun e acc -> Tir.ESeq (e, acc)) in
        let in_place =
          List.fold_right (fun (n, o) acc -> Tir.ELet (o, Tir.EField (Tir.AVar b, n), acc)) olds
            (seq (List.map2 (fun n v ->
                 op Tir_names.record_store_op
                   [ Tir.AVar b; Tir.ALit (March_ast.Ast.LitString n); Tir.AVar v ] Tir.TUnit)
                 names vals)
               (seq (List.map (fun (_, o) -> drop_op env o) olds) (Tir.EAtom (Tir.AVar b)))) in
        let r = var "updr" ty in
        let copied =
          Tir.ELet (r, Tir.EUpdate (Tir.AVar b, List.map2 (fun n v -> (n, Tir.AVar v)) names vals),
                    Tir.ESeq (drop_op env b, Tir.EAtom (Tir.AVar r))) in
        let u = var "updu" Tir.TBool in
        let body =
          Tir.ELet (u, op Tir_names.rc_unique_op [ Tir.AVar b ] Tir.TBool,
            Tir.ECase (Tir.AVar u,
              [ { Tir.br_tag = "True"; br_vars = []; br_body = in_place } ], Some copied)) in
        Provenance.note_glue fname (Provenance.Glue_of_types [ ty ]);
        let fd = { Tir.fn_name = fname; fn_params = b :: vals; fn_ret_ty = ty;
                   fn_body = body; fn_kind = Tir.FnNormal } in
        env.fns <- fd :: env.fns
      end;
      Some { Tir.v_name = fname; v_ty = Tir.TFn (ty :: tys, ty); v_lin = Tir.Unr }
    end

(** [let r = { b with .. } in .. dec_rc b ..]: the update and the release of
    its base, as one call of [update_fn_for]'s function.

    That moves the release up to the update, so what stands between the two
    must not read [b] nor a value borrowed from it ([let x = b.f] with no
    reference of its own).  Two things qualify: a release, and a binding that
    only builds a cell.  Both take over the references they are given, so
    their operands are owned and do not need [b].  An [inc_rc x] reads [x],
    which may be borrowed: it stops the search unless [x] was bound after the
    update.

    The update may be the last step of a longer right-hand side; the steps
    before it stay where they are. *)
let update_in_place (env : env) (e : Tir.expr) : Tir.expr option =
  match e with
  | Tir.ELet (r, rhs, rest) when Pass_switch.on "update-in-place" ->
    let rec update wrap = function
      | Tir.ESeq (a, inner) -> update (fun e -> wrap (Tir.ESeq (a, e))) inner
      | Tir.ELet (x, a, inner) ->
        (match update (fun e -> wrap (Tir.ELet (x, a, e))) inner with
         | Some (_, b, _) when String.equal b.Tir.v_name x.Tir.v_name -> None
         | found -> found)
      | Tir.EUpdate (Tir.AVar b, fields)
        when b.Tir.v_lin = Tir.Unr
          && not (String.equal r.Tir.v_name b.Tir.v_name)
          && not (List.exists (function
              | (_, Tir.AVar v) -> String.equal v.Tir.v_name b.Tir.v_name
              | _ -> false) fields) -> Some (wrap, b, fields)
      | _ -> None in
    let without_release b rest =
      let is n = function Tir.AVar v -> String.equal v.Tir.v_name n | _ -> false in
      let rec builds bound = function
        | Tir.ESeq (Tir.EIncRC a, inner) ->
          List.exists (fun n -> is n a) bound && builds bound inner
        | Tir.ETuple args | Tir.EAlloc (_, args) -> not (List.exists (is b) args)
        | Tir.ERecord fields -> not (List.exists (fun (_, a) -> is b a) fields)
        | _ -> false in
      let rec go bound = function
        | Tir.ESeq (Tir.EDecRC a, rest) when is b a -> Some rest
        | Tir.ESeq ((Tir.EDecRC _ as d), rest) ->
          Option.map (fun rest -> Tir.ESeq (d, rest)) (go bound rest)
        | Tir.ESeq ((Tir.EIncRC a as d), rest) when List.exists (fun n -> is n a) bound ->
          Option.map (fun rest -> Tir.ESeq (d, rest)) (go bound rest)
        | Tir.ELet (v, rhs, rest)
          when not (String.equal v.Tir.v_name b) && builds bound rhs ->
          Option.map (fun rest -> Tir.ELet (v, rhs, rest)) (go (v.Tir.v_name :: bound) rest)
        | _ -> None in
      go [ r.Tir.v_name ] rest in
    (match update Fun.id rhs with
     | None -> None
     | Some (wrap, b, fields) ->
       match without_release b.Tir.v_name rest with
       | None -> None
       | Some rest ->
         Option.map (fun f ->
             Tir.ELet (r, wrap (Tir.EApp (f, Tir.AVar b :: List.map snd fields)), rest))
           (update_fn_for env b.Tir.v_ty fields))
  | _ -> None

(* ── Closure environments ──────────────────────────────────────────────── *)

(** The 1-based [$fvN] indices of the [Repr.Unboxed] aggregates among a
    closure's capture types.  A closure slot is 8 bytes, so such a capture is
    stored as a BOX ([Llvm_ctx.llvm_field_ty] -> ["ptr"]; [Llvm_ctx.coerce]
    allocates it when the environment is built), a fresh rc=1 cell the
    environment alone references.  [Kind.needs_rc_of] is false for the
    aggregate, so nothing that filters captures by it ever released the box:
    one cell leaked per environment
    (specs/progress/2026-10-12-unboxed-aggregate-closure-capture-leak.md).
    Same test as [llvm_field_ty], so the two cannot disagree on which slots
    hold a box. *)
let unboxed_capture_fields (env : env) (cap_tys : Tir.ty list) : int list =
  List.filter_map Fun.id (List.mapi (fun i ty ->
      match ty with
      | Tir.TCon (n, _) when Kind.unboxed_of_type_name env.k_table n <> None ->
        Some (i + 1)
      | _ -> None) cap_tys)

(** True for the RHS of one of the prefix bindings [Defun.lift_lambda] and
    Perceus leave at the head of an apply function: a capture read
    [$clo.$fvN], or the self-binding alias [$clo], either possibly wrapped in a
    protective [EIncRC].  Mirrors [Perceus.insert_apply_fn_clo_drop]'s
    [is_clo_source] — this pass has to recognise the same prefix in order to
    find the release spliced after it. *)
let rec is_clo_source (clo : string) (e : Tir.expr) : bool =
  match e with
  | Tir.EAtom (Tir.AVar src) | Tir.EField (Tir.AVar src, _) ->
    String.equal src.Tir.v_name clo
  | Tir.ESeq ((Tir.EIncRC (Tir.AVar src) | Tir.EAtomicIncRC (Tir.AVar src)), inner)
    when String.equal src.Tir.v_name clo -> is_clo_source clo inner
  | _ -> false

(** [Some field] when [e] reads capture [field] out of [clo] — the [EField]
    half of [is_clo_source], with the self-binding alias excluded. *)
let rec capture_read (clo : string) (e : Tir.expr) : string option =
  match e with
  | Tir.EField (Tir.AVar src, f) when String.equal src.Tir.v_name clo -> Some f
  | Tir.ESeq ((Tir.EIncRC (Tir.AVar src) | Tir.EAtomicIncRC (Tir.AVar src)), inner)
    when String.equal src.Tir.v_name clo -> capture_read clo inner
  | _ -> None

(** The apply-wrapper name for a closure struct:
    ["$Clo_go$0_Main_outer"] -> ["go$apply$0_Main_outer"].
    Inverse of [Tir_names.clo_struct_name] / [apply_fn_name] applied to the same
    (fn_name, lam_uid) pair — the uid is everything after the LAST ['$']
    ([Tir_names.lam_uid] never contains one), which is what keeps a lambda
    whose lowering-minted name itself contains ['$'] (["outer$lam0"],
    ["outer$jp2"]) resolving correctly. *)
let apply_name_of_clo (clo_name : string) : string option =
  if not (Tir_names.is_clo_struct clo_name) then None
  else
    let base = String.sub clo_name 5 (String.length clo_name - 5) in
    match String.rindex_opt base '$' with
    | None -> None
    | Some i ->
      let uid = String.sub base (i + 1) (String.length base - i - 1) in
      if uid = "" then None
      else Some (Tir_names.apply_fn_name ~fn_name:(String.sub base 0 i) ~lam_uid:uid)

(** True iff [clo] is handed to [__try_call] / [__try_call_val] somewhere in
    [e] as the thunk.

    [Borrow.closure_escapes] calls that "not an escape", and for the borrow
    fixpoint it is right: the runtime runs the thunk and lets it go, so a
    value the thunk captures need not be owned by the enclosing function
    (that is what fixed the Depot Transaction.run use-after-free).  It is the
    wrong question for THIS pass.  A join point is non-owning because it is
    minted after Perceus ([opt.join-points]), so nothing incremented what it
    captures.  A try-call thunk is a lambda the program wrote: Perceus saw its
    [alloc $Clo_…] and gave the environment a reference to each capture, by
    moving the last use in or by an [inc_rc] (a borrowed parameter gets one).
    Its apply function then released the environment without releasing those
    references, so every capture leaked one reference per call.  Measured:
    depot's [Pool.with_conn] (`__try_call_val(fn _ -> callback(conn))`) leaked
    the callback closure on every pooled query, about 120 B of RSS per request
    in forgepm under wrk. *)
let rec passed_to_try_call (clo : string) (e : Tir.expr) : bool =
  let is_try = Tir_names.is_try_call in
  let atom_is (a : Tir.atom) =
    match a with Tir.AVar v -> String.equal v.Tir.v_name clo | _ -> false
  in
  match e with
  | Tir.ECallPtr (Tir.AVar f, args) when is_try f.Tir.v_name -> List.exists atom_is args
  | Tir.EApp (callee, args) when is_try callee.Tir.v_name -> List.exists atom_is args
  | Tir.ELet (v, e1, e2) ->
    passed_to_try_call clo e1
    || (not (String.equal v.Tir.v_name clo) && passed_to_try_call clo e2)
  | Tir.ELetRec (fns, body) ->
    passed_to_try_call clo body
    || List.exists (fun fn -> passed_to_try_call clo fn.Tir.fn_body) fns
  | Tir.ECase (_, branches, default) ->
    List.exists (fun br -> passed_to_try_call clo br.Tir.br_body) branches
    || Option.fold ~none:false ~some:(passed_to_try_call clo) default
  | Tir.ESeq (e1, e2) -> passed_to_try_call clo e1 || passed_to_try_call clo e2
  | _ -> false

(** Closure types whose environment OWNS its captures, keyed by apply-fn name.

    This is the gate the first version of this pass was missing, and without it
    the whole idea is unsound.  [Borrow.closure_escapes] states the rule:

    {v A non-escaping closure does not transfer ownership of its captured free
       variables to any longer-lived value — so those captures are borrowing
       dups, not ownership transfers of the caller's reference. v}

    A closure that is only ever the CALLEE of an [ECallPtr] — a join point, an
    immediately-applied lambda — borrows what it captures; the enclosing scope
    still owns those values and still releases them.  Releasing them again when
    the environment dies is a double release.  Measured: without this gate,
    [test/native/node_discovery.march] (whose Msgpack parser is a long chain of
    exactly such join points) died with a guard-page hit in the prologue of a
    recursive list append — a cyclic list built through a dangling pointer, so
    unbounded recursion, which a 16x larger [MARCH_STACK_MAX] did not prevent —
    in 17 of 60 runs against 0 of 60 on main.

    So a closure type qualifies only if EVERY allocation site in the module is
    an [ELet]-bound [EAlloc] whose closure escapes that binding.  The default is
    to leak: an [EStackAlloc], an allocation in a shape this does not recognise,
    or a closure type with no allocation site at all, all disqualify it.
    [Borrow.closure_escapes] is reused verbatim rather than re-derived, so this
    pass and the borrow fixpoint cannot drift apart on the one question that
    decides whether the release is a reclaim or a double free.  The one
    addition is a thunk handed to [__try_call*] ([passed_to_try_call]): not an
    escape for the borrow fixpoint, but Perceus gave its environment its
    captures, so it owns them. *)
let owning_apply_fns (m : Tir.tir_module) : (string, unit) Hashtbl.t =
  (* clo type name -> false as soon as one site fails to transfer ownership. *)
  let verdict : (string, bool) Hashtbl.t = Hashtbl.create 64 in
  let note name ok =
    match Hashtbl.find_opt verdict name with
    | Some false -> ()
    | _ -> Hashtbl.replace verdict name ok
  in
  (* [k] says where the value of [e] goes, so an allocation in TAIL position
     is judged by its destination rather than latched to false:
     - [`Returned]: the enclosing function returns it.  A returned closure
       escapes ([Borrow.closure_escapes]' "returned" rule), and a closure
       allocation that is not ELet-bound is one [Borrow.owned_in]'s
       non-escaping exception never applies to, so its captures were
       transferred in: its environment owns them.  This is the shape of every
       closure FACTORY (`fn mk(a, b) = fn x -> ...`), which the first version
       of this gate declined outright.
     - [`Bound (v, body)]: the tail of an ELet right-hand side flows into [v],
       so the verdict is [v]'s escape through [body].
     - [`Unknown]: a position this does not analyse (the left of an ESeq).
       Fail closed. *)
  let rec scan (k : [ `Returned | `Bound of Tir.var * Tir.expr | `Unknown ])
      (e : Tir.expr) : unit =
    match e with
    | Tir.ELet (_, Tir.EStackAlloc (Tir.TCon (n, _), _), e2)
      when Tir_names.is_clo_struct n ->
      (* A stack-promoted environment is not a heap cell at all: it must never
         be handed to a release whose IS_HEAP_PTR guard would accept the stack
         address. *)
      note n false; scan k e2
    | Tir.EStackAlloc (Tir.TCon (n, _), _) when Tir_names.is_clo_struct n ->
      note n false
    | (Tir.EAlloc (Tir.TCon (n, _), _) | Tir.EReuse (_, Tir.TCon (n, _), _))
      when Tir_names.is_clo_struct n ->
      (* An [EReuse] of a closure struct is the same allocation after FBIP
         recycled a dying cell for it (Map.node_fold's [go] reuses the
         [HBranch] it destructured).  Perceus placed its RC ops while it was
         still an [EAlloc], judging it with this same [closure_escapes], so it
         is judged the same here.  Without this arm the type had no noted
         allocation site, was never owning, and its environment's death
         released nothing it held: every [Map.fold] with a capturing closure
         leaked that closure (one per fold; ClusterNode.collect_tombstones,
         twice per cluster session;
         specs/progress/2026-10-07-reused-closure-captures-leak.md).
         Do NOT reach this arm from an ELet by descending into the allocation
         with the wrong context: that is how the first version latched EVERY
         closure type to false and silently turned the pass off.  The ELet arm
         passes [`Bound], which is the judgement it used to make inline. *)
      note n (match k with
          | `Returned -> true
          | `Bound (v, body) ->
            Borrow.closure_escapes v.Tir.v_name body
            || passed_to_try_call v.Tir.v_name body
          | `Unknown -> false)
    | Tir.ELet (v, e1, e2) -> scan (`Bound (v, e2)) e1; scan k e2
    | Tir.ESeq (e1, e2) -> scan `Unknown e1; scan k e2
    | Tir.ELetRec (fns, body) ->
      List.iter (fun f -> scan `Returned f.Tir.fn_body) fns; scan k body
    | Tir.ECase (_, brs, def) ->
      List.iter (fun br -> scan k br.Tir.br_body) brs;
      Option.iter (scan k) def
    | _ -> ()
  in
  List.iter (fun f -> scan `Returned f.Tir.fn_body) m.Tir.tm_fns;
  let owning = Hashtbl.create 64 in
  Hashtbl.iter (fun clo_name ok ->
      if ok then
        match apply_name_of_clo clo_name with
        | Some apply_name -> Hashtbl.replace owning apply_name ()
        | None -> ()) verdict;
  owning

(** Apply functions of closures handed to [__try_call*] ([passed_to_try_call]
    at an [ELet]-bound allocation site).  [rewrite_apply_clo_drop] gives them
    its [eager] release. *)
let try_thunk_apply_fns (m : Tir.tir_module) : (string, unit) Hashtbl.t =
  let out = Hashtbl.create 16 in
  let rec scan (e : Tir.expr) : unit =
    match e with
    | Tir.ELet (v, ((Tir.EAlloc (Tir.TCon (n, _), _) | Tir.EReuse (_, Tir.TCon (n, _), _))), e2)
      when Tir_names.is_clo_struct n ->
      (if passed_to_try_call v.Tir.v_name e2 then
         match apply_name_of_clo n with
         | Some a -> Hashtbl.replace out a ()
         | None -> ());
      scan e2
    | Tir.ELet (_, e1, e2) | Tir.ESeq (e1, e2) -> scan e1; scan e2
    | Tir.ELetRec (fns, body) ->
      List.iter (fun f -> scan f.Tir.fn_body) fns; scan body
    | Tir.ECase (_, brs, def) ->
      List.iter (fun br -> scan br.Tir.br_body) brs; Option.iter scan def
    | _ -> ()
  in
  List.iter (fun f -> scan f.Tir.fn_body) m.Tir.tm_fns;
  out

(** Release a capturing apply function's captures when its own release of the
    environment is the one that frees it.

    Perceus splices [dec_rc $clo] just after the prefix of capture reads
    ([Perceus.insert_apply_fn_clo_drop]).  The captures that prefix loaded are
    BORROWED from the environment: nothing in the body owns a reference to
    one.  So the frame must keep its reference to the environment until its
    last read of a capture, and the release is MOVED from the splice point to
    every tail, where it becomes

    {v  let $freed = march_decrc_freed($clo) in
        case $freed of True -> drop c1 ; drop c2 | _ -> () v}

    over the capture locals the prefix loaded.  Those locals are in scope at
    every tail (their bindings dominate the whole body), and each is released
    exactly once, on exactly the path where the environment died owning it.

    {b Why not leave the release at the splice point.}  Until 2026-11-12 the
    release stayed there and only the child releases were deferred to the
    tails.  That is sound only if nothing else can free the environment while
    the body runs, and something can: another holder of the same closure.
    [Parallel.pmap] runs one closure on several workers at once.  Worker A's
    release does not free the environment (B still holds it); B's release
    does, and B drops the captured array at its tail; A is still walking that
    array.  [test/native/native_arr_pmap_capture.march] crashed in about a
    third of its runs (heap corruption, found in mimalloc's free-list walk at
    thread exit), [pmap_shared_closure_capture.march] in 29 of 30.  A deep drop
    of the closure value elsewhere (its [$clodrop$] glue) is the same hazard.

    An earlier attempt at moving the release (recorded here before) saw
    [test/native/node_discovery.march] die of unbounded recursion; a release
    placed AFTER a tail call turns a folded self-recursive loop into real
    recursion.  This placement never does that:

    - A tail that reads no capture: the release goes in front of it.
    - A tail CALL to March code that reads a capture: in front of it, when the
      callee is kept alive another way: either every occurrence of the capture
      in the call is covered by the run of [inc_rc c] Perceus put right before
      it (the callee owns a reference), or the call is a self-call through
      [$clo] or its self-binding alias (the callee owns a reference to the
      very environment the capture lives in).  A capture the call reads
      without owning is left out of the release on the freeing path (a leak
      on that one path, the safe direction), as before.
    - Any other tail that reads a capture (a builtin, an extern, a call to a
      module function that borrows the capture without either cover) is bound
      first and released after: `let r = tail in (release; r)`.  None of
      these is a self-call, so no folded loop is unfolded.

    A self-alias's release ([dec_rc go] in a recursive closure) stays where
    Perceus put it: this frame's own [$clo] reference is still held there, so
    it cannot free anything the body reads, and only one of the two releases
    can reach zero.

    Leaves the body untouched unless the expected shape is found — a prefix of
    [$clo]-source bindings followed by [ESeq (EDecRC $clo, rest)].  Anything
    else means Perceus spliced no release here (a capture-free apply function,
    the REPL-only arm) and there is nothing to pair child releases with. *)
let rewrite_apply_clo_drop ?(module_fns : (string, unit) Hashtbl.t option)
    ?(heap = true) ?(eager = false) ?(boxes : int list = []) (env : env)
    (body : Tir.expr) : Tir.expr =
  let clo = Tir_names.clo_param_name in
  let clo_var =
    { Tir.v_name = clo; v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr } in
  let unit_expr = Tir.ETuple [] in
  (* Capture locals, in prefix order, that are worth releasing.  A capture read
     twice binds twice; only the first binding is kept, so the environment's
     single reference is released once.  [heap = false] (an environment that
     borrows its heap captures) keeps none: only the [boxes] are its own. *)
  let seen_fields = Hashtbl.create 4 in
  let captures = ref [] in
  let note_capture field (v : Tir.var) =
    if heap && Kind.needs_rc_of env.k_table v.Tir.v_ty && not (Hashtbl.mem seen_fields field)
    then begin
      Hashtbl.add seen_fields field ();
      captures := v :: !captures
    end
  in
  let drop_ops_for (only : Tir.var -> bool) =
    List.rev_map (drop_op env) (List.filter only !captures)
  in
  let rec chain = function
    | [] -> unit_expr
    | [last] -> last
    | op :: rest -> Tir.ESeq (op, chain rest)
  in
  (* [incs] is the run of [inc_rc x] statements IMMEDIATELY before the node
     being visited (reset by anything else but a release of an unrelated
     variable, [releases_other]), as a list of variable names with one entry
     per inc.  See the tail-call case below. *)
  let is_capture n = List.exists (fun (c : Tir.var) -> String.equal c.Tir.v_name n) !captures in
  let releases_other (incs : string list) (e : Tir.expr) : bool =
    let unrelated n = not (is_capture n) && not (List.mem n incs) && not (String.equal n clo) in
    incs <> [] &&
    (match e with
     | Tir.EDecRC (Tir.AVar x) | Tir.EAtomicDecRC (Tir.AVar x) | Tir.EFree (Tir.AVar x) ->
       unrelated x.Tir.v_name
     | Tir.EApp (f, [ Tir.AVar x ]) ->
       String.starts_with ~prefix:Tir_names.drop_fn_prefix f.Tir.v_name
       && unrelated x.Tir.v_name
     | _ -> false)
  in
  (* [aliases] maps a name to the capture it reads INTO: a pattern variable of
     a [case] on a capture (or on such a name), and a [let] that copies or
     projects one.  Each is borrowed from the capture, not a reference of its
     own, so releasing the capture frees what it names.  `match src do
     Pair(a, b) -> string_concat(a, b) end` has a tail naming only [a] and
     [b]; asking [used] about [src] alone released the environment in front
     of the call, and the builtin read freed strings
     (specs/progress/2026-11-06-closure-borrowed-tail-call-uaf.md). *)
  let root_of aliases n =
    if is_capture n then Some n else List.assoc_opt n aliases in
  let alias_all aliases (scrut : Tir.atom) (vs : Tir.var list) =
    match scrut with
    | Tir.AVar x ->
      (match root_of aliases x.Tir.v_name with
       (* Only a heap value can dangle: an [Int] read out of a capture
          (`b.data_fd`) is a copy, and counting it would withhold the
          capture's release for nothing. *)
       | Some r ->
         List.filter_map (fun (v : Tir.var) ->
             if Kind.needs_rc_of env.k_table v.Tir.v_ty
             then Some (v.Tir.v_name, r) else None) vs
         @ aliases
       | None -> aliases)
    | _ -> aliases
  in
  (* Names bound to [$clo] itself in the prefix (the self-binding alias of a
     recursive closure), filled by [walk] before anything is pushed. *)
  let clo_aliases : (string, unit) Hashtbl.t = Hashtbl.create 4 in
  (* [rel k] wraps [k freed] in the release whose outcome [freed] names: for
     the environment's own release that is the release itself, placed at the
     tail ([moved]); for a self-alias's release, which stays where Perceus put
     it, it is just [k] applied to that release's flag. *)
  let rec push ?(incs : string list = []) ?(aliases : (string * string) list = [])
      ~(moved : bool) (rel : (Tir.var -> Tir.expr) -> Tir.expr) (e : Tir.expr) : Tir.expr =
    match e with
    | Tir.ELet (v, e1, e2) ->
      let aliases = match e1 with
        | Tir.EAtom a | Tir.EField (a, _) -> alias_all aliases a [v]
        (* A rebinding shadows whatever the name aliased before. *)
        | _ -> List.remove_assoc v.Tir.v_name aliases
      in
      Tir.ELet (v, e1, push ~aliases ~moved rel e2)
    | Tir.ESeq ((Tir.EIncRC (Tir.AVar v) as e1), e2) ->
      Tir.ESeq (e1, push ~incs:(v.Tir.v_name :: incs) ~aliases ~moved rel e2)
    (* A release of some OTHER variable between those incs and the tail (the
       owned-aggregate parameter drop [Perceus] places right before a tail:
       `fn (_p, s) -> body(s)` releases [_p] there) does not touch the
       captures, so the run of incs it interrupts still covers the call.
       Resetting on it left SessionNode.run_cluster_with's role closure
       leaking the role function it captured, once per cluster session
       (specs/progress/2026-10-07-reused-closure-captures-leak.md). *)
    | Tir.ESeq (e1, e2) when releases_other incs e1 ->
      Tir.ESeq (e1, push ~incs ~aliases ~moved rel e2)
    | Tir.ESeq (e1, e2) -> Tir.ESeq (e1, push ~aliases ~moved rel e2)
    | Tir.ELetRec (fns, inner) -> Tir.ELetRec (fns, push ~aliases ~moved rel inner)
    | Tir.ECase (a, branches, default) ->
      Tir.ECase (a,
        List.map (fun br ->
            let aliases = alias_all aliases a br.Tir.br_vars in
            { br with Tir.br_body = push ~aliases ~moved rel br.Tir.br_body })
          branches,
        Option.map (push ~aliases ~moved rel) default)
    | tail ->
      let guarded only freed =
        Tir.ECase (Tir.AVar freed,
          [ { Tir.br_tag = "True"; br_vars = []; br_body = chain (drop_ops_for only) } ],
          Some unit_expr)
      in
      (* The release must not precede a tail that still USES a capture.
         `fn s -> a ++ s ++ b` has the tail `string_concat3(a, s, b)`, so a
         release placed in front of it freed `a` and `b` and then concatenated
         them: a wrong value the second time the closure ran and killed its
         environment.  The pass got away with this only while its gate declined
         every closure factory; see [owning_apply_fns].
         - A tail that uses no capture keeps the release in front, as before.
         - A tail CALL that uses one, to March code (a module function, or
           any indirect call), releases only the captures it does not use.
           The used ones leak on this one path, the safe direction, and the
           call stays a tail call.  Binding it would put work after the call
           on EVERY invocation, not only the one that frees the environment,
           so a self- or mutually-recursive apply fn that llvm_tco folds into
           a loop would grow a frame per iteration.
         - Any other tail that uses one is bound first and released after:
           `let r = tail in (release; r)`.  That includes a call to a builtin
           or extern (not a module function), which cannot recurse back.  A
           consuming use in the tail took its own reference, so releasing
           the environment's afterwards is balanced. *)
      (* A capture's names: its own and every alias reading into it. *)
      let names_of (v : Tir.var) =
        v.Tir.v_name
        :: List.filter_map (fun (a, r) ->
            if String.equal r v.Tir.v_name then Some a else None) aliases in
      let used (v : Tir.var) =
        List.exists (fun n -> Perceus_liveness.name_free_in n tail) (names_of v) in
      let may_recurse = match tail with
        | Tir.ECallPtr _ -> true
        | Tir.EApp (f, _) ->
          (match module_fns with
           | Some fns -> Hashtbl.mem fns f.Tir.v_name
           | None -> true)
        | _ -> false
      in
      (* A capture the tail call passes on is released at the tail too, when
         Perceus already took an owned reference for EVERY occurrence of it in
         the call: the run of [inc_rc c] just before the tail (the borrowed ->
         owned hand-off of the capture to the callee) holds the value alive
         across the call, so dropping the environment's own reference here
         cannot free anything the call still reads.  Without this the
         environment's reference to a capture the tail forwards was never
         released: [Seq.from_list]'s lambda `fn(acc, f) -> go(xs, acc, f)`
         leaked `go` and the list on every use of the sequence.  Only a call
         whose every capture occurrence is covered by an inc qualifies; a
         capture that is also read in a borrowed position keeps the
         conservative leak. *)
      let call_atoms = match tail with
        | Tir.ECallPtr (f, args) -> Some (f :: args)
        | Tir.EApp (f, args) -> Some (Tir.AVar f :: args)
        | _ -> None
      in
      let covered (v : Tir.var) =
        match call_atoms with
        | None -> false
        | Some atoms ->
          let names = List.filter_map (function
              | Tir.AVar a -> Some a.Tir.v_name | _ -> None) atoms in
          List.for_all (fun n ->
              let count l = List.length (List.filter (String.equal n) l) in
              count incs >= count names)
            (names_of v)
      in
      (* A self-call through the environment ([go(…)] on [$clo] or its
         self-binding alias) hands the callee an owned reference to the very
         environment the capture lives in, so the capture outlives the call
         whatever this frame's release does.  Any other call that reads a
         capture it does not own is only safe while THIS frame still holds the
         environment: once the release has run and not freed it, a concurrent
         holder (another worker calling the same closure under Parallel.pmap,
         or a deep drop of the closure value) may free the environment and the
         capture with it while the callee is still reading it.  With the
         release at the tail, that call is bound first and released after. *)
      let self_call = match tail with
        | Tir.ECallPtr (Tir.AVar f, _) ->
          String.equal f.Tir.v_name clo || Hashtbl.mem clo_aliases f.Tir.v_name
        | _ -> false
      in
      let borrowed_by_call =
        List.exists (fun v -> used v && not (covered v)) !captures in
      let bind_after () =
        let r = { Tir.v_name = fresh env "cres"; v_ty = Tir.TVar "_";
                  v_lin = Tir.Unr } in
        Tir.ELet (r, tail,
          rel (fun freed -> Tir.ESeq (guarded (fun _ -> true) freed, Tir.EAtom (Tir.AVar r))))
      in
      if not (List.exists used !captures) then
        rel (fun freed -> Tir.ESeq (guarded (fun _ -> true) freed, tail))
      else if may_recurse && not (moved && borrowed_by_call && not self_call) then
        rel (fun freed -> Tir.ESeq (guarded (fun v -> not (used v) || covered v) freed, tail))
      else bind_after ()
  in
  let decrc_freed_fn =
    { Tir.v_name = "march_decrc_freed";
      v_ty = Tir.TFn ([Tir.TPtr Tir.TUnit], Tir.TBool); v_lin = Tir.Unr } in
  (* An unboxed-aggregate capture ([boxes], by [$fvN] index) lives in its
     8-byte slot as a BOX [Llvm_ctx.coerce] built when the environment was
     allocated: a fresh cell nothing but the environment references.  The
     prefix copied the struct OUT of it (or never read it), so the box is dead
     the moment the environment is: its raw slot word is loaded as a
     [Ptr(Unit)] BEFORE the release (which may free the cell) and released
     right after it, on the path where that release freed the environment.
     Unlike a heap capture this needs no tail placement: nothing in the body
     reads the box. *)
  (* [release target k]: load the box slots, release [target] remembering
     whether that freed it, release the boxes on that path, then [k freed]. *)
  let release (target : Tir.var) (k : Tir.var -> Tir.expr) : Tir.expr =
    let freed = { Tir.v_name = fresh env "cfree"; v_ty = Tir.TBool;
                  v_lin = Tir.Unr } in
    let box_vars = List.map (fun i ->
        ({ Tir.v_name = fresh env "cub"; v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr },
         Tir_names.fv_field i)) boxes in
    let rest' = k freed in
    let after =
      if box_vars = [] then rest'
      else
        Tir.ESeq (Tir.ECase (Tir.AVar freed,
            [ { Tir.br_tag = "True"; br_vars = [];
                br_body = chain (List.map (fun (v, _) -> Tir.EDecRC (Tir.AVar v)) box_vars) } ],
            Some unit_expr), rest')
    in
    List.fold_right (fun (v, field) acc ->
        Tir.ELet (v, Tir.EField (Tir.AVar target, field), acc))
      box_vars
      (Tir.ELet (freed, Tir.EApp (decrc_freed_fn, [Tir.AVar target]), after))
  in
  (* A release that stays where Perceus spliced it: a self-alias's (the
     environment's own reference is still held, so it cannot free anything
     the body reads), or the environment's own when it captured nothing
     borrowed (only [boxes], whose structs the prefix already copied out). *)
  let freed_release (target : Tir.var) (rest : Tir.expr) : Tir.expr =
    release target (fun freed ->
        if !captures = [] then rest
        else push ~moved:false (fun k -> k freed) rest)
  in
  (* The environment's own release, moved to every tail: the captures are
     borrowed from the environment, so they are only safe to read while this
     frame still holds it.  See [rewrite_apply_clo_drop]. *)
  let tail_release (rest : Tir.expr) : Tir.expr =
    push ~moved:true (release clo_var) rest
  in
  (* The SELF-BINDING ALIAS's release needs the same treatment, and in a
     self-recursive apply function it is the one that actually frees.
     `let go = inc_rc $clo; $clo in … dec_rc $clo; … dec_rc go` is what Perceus
     emits for [List.map]'s inner loop: the dup keeps the environment alive past
     the spliced [dec_rc $clo] (which therefore frees nothing and whose guard
     never fires), the reference is handed down the recursion, and the last
     iteration's [dec_rc go] is the release that reaches zero — shallow, so the
     captured lambda leaked once per [map] call.  Rewriting both releases is
     safe because only ONE of them can reach zero, so exactly one guard fires. *)
  let rec rewrite_alias_drops (e : Tir.expr) : Tir.expr =
    match e with
    | Tir.ESeq (Tir.EDecRC (Tir.AVar v), rest)
      when Hashtbl.mem clo_aliases v.Tir.v_name ->
      freed_release v (rewrite_alias_drops rest)
    | Tir.ELet (v, e1, e2) ->
      Tir.ELet (v, rewrite_alias_drops e1, rewrite_alias_drops e2)
    | Tir.ESeq (e1, e2) ->
      Tir.ESeq (rewrite_alias_drops e1, rewrite_alias_drops e2)
    | Tir.ELetRec (fns, inner) -> Tir.ELetRec (fns, rewrite_alias_drops inner)
    | Tir.ECase (a, branches, default) ->
      Tir.ECase (a,
        List.map (fun br ->
            { br with Tir.br_body = rewrite_alias_drops br.Tir.br_body })
          branches,
        Option.map rewrite_alias_drops default)
    | other -> other
  in
  (* A thunk handed to [__try_call*] ([eager]): its body is the code most
     likely to panic, and a caught panic skips every tail, so a release moved
     to the tails would leave the environment allocated on every caught panic
     (cap_runtime_slot's fast_paths_no_leak: one environment per caught
     [panic]).  Instead the frame takes its own reference to each capture
     ([inc_rc]) while it still holds the environment, releases the
     environment at the splice point (dropping the captures on the path where
     that freed it), and drops its own references at every tail.  Owning the
     captures makes the early release safe against a concurrent holder too.
     A caught panic then leaks only the frame's references to the captures,
     as any caught panic leaks what its frame owned.  Used only when work
     follows a call in the body ([bare_tail_call] says why). *)
  (* A body that is only a call (after Perceus' [inc_rc]s for it) keeps the
     tail placement: [push] puts the release in front of the call, so a panic
     in the callee finds the environment already released, and the callee
     owns what it was handed.  [eager_release] would instead strand the
     frame's own references on that panic. *)
  let rec bare_tail_call (e : Tir.expr) : bool =
    match e with
    | Tir.ESeq (Tir.EIncRC _, e2) -> bare_tail_call e2
    | Tir.ECallPtr _ | Tir.EApp _ -> true
    | _ -> false
  in
  let eager_release (rest : Tir.expr) : Tir.expr =
    let caps = List.rev !captures in
    let drops () = chain (List.map (drop_op env) caps) in
    let rec at_tails (e : Tir.expr) : Tir.expr =
      match e with
      | Tir.ELet (v, e1, e2) -> Tir.ELet (v, e1, at_tails e2)
      | Tir.ESeq (e1, e2) -> Tir.ESeq (e1, at_tails e2)
      | Tir.ELetRec (fns, inner) -> Tir.ELetRec (fns, at_tails inner)
      | Tir.ECase (a, branches, default) ->
        Tir.ECase (a,
          List.map (fun br -> { br with Tir.br_body = at_tails br.Tir.br_body }) branches,
          Option.map at_tails default)
      | tail ->
        let r = { Tir.v_name = fresh env "cres"; v_ty = Tir.TVar "_"; v_lin = Tir.Unr } in
        Tir.ELet (r, tail, Tir.ESeq (drops (), Tir.EAtom (Tir.AVar r)))
    in
    let incs body =
      List.fold_right (fun (c : Tir.var) acc -> Tir.ESeq (Tir.EIncRC (Tir.AVar c), acc))
        caps body in
    incs (release clo_var (fun freed ->
        Tir.ESeq (Tir.ECase (Tir.AVar freed,
            [ { Tir.br_tag = "True"; br_vars = []; br_body = drops () } ],
            Some unit_expr),
          at_tails rest)))
  in
  let rec walk (e : Tir.expr) : Tir.expr option =
    match e with
    | Tir.ELet (v, e1, rest) when is_clo_source clo e1 ->
      (match capture_read clo e1 with
       | Some field -> note_capture field v
       | None -> Hashtbl.replace clo_aliases v.Tir.v_name ());
      Option.map (fun rest' -> Tir.ELet (v, e1, rest')) (walk rest)
    | Tir.ESeq (Tir.EDecRC (Tir.AVar v), rest) when String.equal v.Tir.v_name clo ->
      if !captures = [] && boxes = [] then None
      else if !captures = [] then Some (freed_release clo_var (rewrite_alias_drops rest))
      else if eager && Hashtbl.length clo_aliases = 0 && not (bare_tail_call rest)
      then Some (eager_release rest)
      else Some (tail_release (rewrite_alias_drops rest))
    | _ -> None
  in
  match walk body with Some body' -> body' | None -> body


(* ── Rewriting bare drops at their use sites ───────────────────────────── *)

let rewrite_dec env (atom : Tir.atom) (orig : Tir.expr) : Tir.expr =
  match atom with
  | Tir.AVar v ->
    let v = match v.Tir.v_ty, Hashtbl.find_opt env.binder_tys v.Tir.v_name with
      | Tir.TVar _, Some ty -> { v with Tir.v_ty = ty }
      | _ -> v in
    (match drop_fn_for env v.Tir.v_ty with
     | Some fname ->
       let f = { Tir.v_name = fname;
                 v_ty = Tir.TFn ([v.Tir.v_ty], Tir.TUnit);
                 v_lin = Tir.Unr } in
       Tir.EApp (f, [Tir.AVar v])
     | None -> orig)
  | _ -> orig

(** A closure environment built and dropped on the spot, never called:
    [let c = inc_rc x; ...; alloc $Clo_f(apply, x, ...) in dec_rc c; rest]
    with [c] dead in [rest].  Lowering allocates a match's fall-through
    join-point closure at the head of every arm that may reach it, and an arm
    that cannot reach it (inlined, or returning directly) is left holding the
    allocation and a SHALLOW outer release of it.  The release frees the cell
    but never the references Perceus took for it, so every capture it dup'd
    leaked one count per execution of the arm — [Seq.from_string_lines]'s
    trailing-empty strip leaked each string it kept.  The pair is dead: drop
    the allocation, the release, and the dups that fed it. *)
let dead_clo_pair (env : env) (e : Tir.expr) : Tir.expr option =
  match e with
  | Tir.ELet (c, rhs, Tir.ESeq (Tir.EDecRC (Tir.AVar c'), rest))
    when String.equal c.Tir.v_name c'.Tir.v_name
         && not (Perceus_liveness.name_free_in c.Tir.v_name rest) ->
    let rec shape (x : Tir.expr) (dups : string list) =
      match x with
      | Tir.ESeq (Tir.EIncRC (Tir.AVar a), inner) ->
        shape inner (a.Tir.v_name :: dups)
      | Tir.EAlloc (Tir.TCon (n, _), _ :: caps)
        when Tir_names.is_clo_struct n ->
        let cap_vars = List.filter_map (function
            | Tir.AVar v -> Some v | _ -> None) caps in
        if List.for_all (fun d ->
            List.exists (fun (v : Tir.var) -> String.equal v.Tir.v_name d)
              cap_vars) dups
        then Some (dups, cap_vars) else None
      | _ -> None
    in
    (match shape rhs [] with
     | None -> None
     | Some (dups, cap_vars) ->
       (* A capture with no dup was MOVED into the environment (its last use):
          the environment owned that reference, so the dead environment's
          owner must release it — and the shallow release of the cell never
          did.  Only when the value is not read again; otherwise it was a
          borrow and stays as it was. *)
       let seen = Hashtbl.create 4 in
       let released =
         List.filter (fun (v : Tir.var) ->
             if Hashtbl.mem seen v.Tir.v_name then false
             else begin
               Hashtbl.add seen v.Tir.v_name ();
               Kind.needs_rc_of env.k_table v.Tir.v_ty
               && v.Tir.v_lin = Tir.Unr
               && not (List.mem v.Tir.v_name dups)
               && Hashtbl.mem env.owned_locals v.Tir.v_name
               && not (Perceus_liveness.name_free_in v.Tir.v_name rest)
             end) cap_vars
       in
       Some (List.fold_right (fun v acc ->
           Tir.ESeq (Tir.EDecRC (Tir.AVar v), acc)) released rest))
  | _ -> None

(** The release of a closure environment whose allocation site this
    function has seen ([env.clo_caps]), made deep: a bare [dec_rc c] on a
    closure value frees the cell and nothing it captured.  [dead_clo_pair]
    removes the one shape where the release is adjacent to the allocation;
    a match's fall-through join point is released wherever the arm that
    allocated it turns out not to call it — one arm of a later [case], the
    closure being called in the other — and a join point that captures
    another join point's closure is released by that closure's own deep
    drop.  Same discipline as [build_aggregate_drop_fn]: release the cell,
    and only when that freed it release what it owned.  Nothing is loaded
    from the cell — the captures are the atoms the allocation stored, still
    in scope and still valid here (the cell's reference to each is the one
    being released). *)
let rec dead_clo_release (env : env) (c : Tir.var) (caps : Tir.var list) : Tir.expr =
  let unit_expr = Tir.ETuple [] in
  let ops =
    List.map (fun (v : Tir.var) ->
        (* A captured closure whose allocation this function saw: release it
           the same way, so a join-point CHAIN (each fall-through closure
           capturing the enclosing one, down to the match's live variables)
           is walked instead of stopping at the first cell.  Its type is a
           function type, which [drop_fn_for] has no drop for, so without
           this arm the release below stayed shallow and the whole chain —
           an HTTP router's request Conn, ~1 KiB per request — leaked. *)
        match Hashtbl.find_opt env.clo_caps v.Tir.v_name with
        | Some inner_caps -> dead_clo_release env v inner_caps
        | None ->
        if may_be_non_heap env v.Tir.v_ty then Tir.EDecRC (Tir.AVar v) else
        match drop_fn_for env v.Tir.v_ty with
        | Some callee ->
          let f = { Tir.v_name = callee;
                    v_ty = Tir.TFn ([v.Tir.v_ty], Tir.TUnit);
                    v_lin = Tir.Unr } in
          Tir.EApp (f, [Tir.AVar v])
        | None -> Tir.EDecRC (Tir.AVar v))
      caps
  in
  let rec chain = function
    | [] -> unit_expr
    | [last] -> last
    | op :: rest -> Tir.ESeq (op, chain rest)
  in
  let freed = { Tir.v_name = fresh env "cfree"; v_ty = Tir.TBool;
                v_lin = Tir.Unr } in
  let decrc_freed =
    { Tir.v_name = "march_decrc_freed";
      v_ty = Tir.TFn ([Tir.TPtr Tir.TUnit], Tir.TBool); v_lin = Tir.Unr } in
  Tir.ELet (freed, Tir.EApp (decrc_freed, [Tir.AVar c]),
    Tir.ECase (Tir.AVar freed,
      [ { Tir.br_tag = "True"; br_vars = []; br_body = chain ops } ],
      Some unit_expr))

(** The heap captures a closure allocation stores, when [rhs] is one
    (possibly behind the run of [inc_rc]s Perceus put in front of it). *)
let rec clo_alloc_caps (env : env) (rhs : Tir.expr) : Tir.var list option =
  match rhs with
  | Tir.ESeq (Tir.EIncRC _, inner) -> clo_alloc_caps env inner
  (* Perceus's FBIP turns the allocation into a reuse of a dead cell
     ([reuse $f as $Clo_…]) when a same-size scrutinee dies right there — a
     nested-pattern join point reusing the matched Cons cell is the common
     case.  Same closure, same captures. *)
  | Tir.EAlloc (Tir.TCon (n, _), _ :: caps)
  | Tir.EReuse (_, Tir.TCon (n, _), _ :: caps) when Tir_names.is_clo_struct n ->
    let seen = Hashtbl.create 4 in
    Some (List.filter_map (function
        | Tir.AVar v when Kind.needs_rc_of env.k_table v.Tir.v_ty
                       && not (Hashtbl.mem seen v.Tir.v_name) ->
          Hashtbl.add seen v.Tir.v_name (); Some v
        | _ -> None) caps)
  | _ -> None

let rec rewrite env (e : Tir.expr) : Tir.expr =
  match dead_clo_pair env e with
  | Some rest -> rewrite env rest
  | None ->
  match Option.value (update_in_place env e) ~default:e with
  | Tir.EDecRC (Tir.AVar c) when Hashtbl.mem env.clo_caps c.Tir.v_name ->
    dead_clo_release env c (Hashtbl.find env.clo_caps c.Tir.v_name)
  | Tir.EDecRC a -> rewrite_dec env a e
  (* EAtomicDecRC is left alone: it marks a value that may be shared across
     actors, where the box's own release must stay a single atomic op and the
     children's ownership is not this site's to reason about. *)
  | Tir.ELet (v, e1, e2) ->
    (* Record the binding BEFORE rewriting the body (OCaml evaluates the
       constructor arguments right to left). *)
    (match e1 with
     | Tir.EApp _ | Tir.ECallPtr _ | Tir.EAlloc _ ->
       Hashtbl.replace env.owned_locals v.Tir.v_name ()
     | _ -> ());
    (* A rebinding of the name shadows any closure environment it held. *)
    (match clo_alloc_caps env e1 with
     | Some (_ :: _ as caps) -> Hashtbl.replace env.clo_caps v.Tir.v_name caps
     | _ -> Hashtbl.remove env.clo_caps v.Tir.v_name);
    let e1' = rewrite env e1 in
    let e2' = rewrite env e2 in
    Tir.ELet (v, e1', e2')
  | Tir.ESeq (e1, e2) -> Tir.ESeq (rewrite env e1, rewrite env e2)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun f ->
        { f with Tir.fn_body = rewrite env f.Tir.fn_body }) fns,
      rewrite env body)
  | Tir.ECase (scrut, brs, def) ->
    (* A branch's leading dec of the SCRUTINEE is the destructuring drop that
       llvm_case.ml's strip_scrut_decrc consumes — the arm has already taken
       over the extracted children, so rewriting it into a deep drop would
       release them twice.  Leave it; rewrite everything else, including other
       variables' decs that add_cross_decrcs prepends into the same leading
       run. *)
    let sn = match scrut with Tir.AVar v -> Some v.Tir.v_name | _ -> None in
    let is_scrut_dec op =
      match sn, op with
      | Some n, (Tir.EDecRC (Tir.AVar v) | Tir.EAtomicDecRC (Tir.AVar v)) ->
        String.equal v.Tir.v_name n
      | _ -> false
    in
    (* [strip_scrut_decrc] finds the scrutinee's dec by walking the run of
       BARE dec ops at the arm head; a rewritten release in front of it — a
       [__drop$T] call that add_cross_decrcs' dec of an aggregate becomes, or
       a closure environment's [dead_clo_release] — is not a bare dec, so the
       walk stopped short and the scrutinee's dec was emitted PLAIN: the cell
       was freed with its fields neither inherited nor dup'd, and the arm then
       read them (bench/timsort.march's `Sort.enforce_invariants`, a
       use-after-free SIGSEGV).  The ops in the run are independent releases,
       so the scrutinee's dec is moved to the head and everything else,
       rewritten, follows it. *)
    let rewrite_body body =
      let rec split acc body =
        match body with
        | Tir.ESeq (((Tir.EDecRC _ | Tir.EAtomicDecRC _ | Tir.EFree _) as op), rest) ->
          split (op :: acc) rest
        | _ -> (List.rev acc, body)
      in
      let (run, rest) = split [] body in
      let rest' = match rest with
        | op when is_scrut_dec op -> op
        | _ -> rewrite env rest
      in
      let (scrut_ops, others) = List.partition is_scrut_dec run in
      List.fold_right (fun op acc -> Tir.ESeq (op, acc))
        (scrut_ops @ List.map (rewrite env) others) rest'
    in
    refine_binders env scrut brs;
    Tir.ECase (scrut,
      List.map (fun br -> { br with Tir.br_body = rewrite_body br.Tir.br_body }) brs,
      Option.map (rewrite env) def)
  | _ -> e

(** Record, for each erased binder of [brs], the type its position has in the
    scrutinee's type: a tuple's element, or a constructor's field with the
    type's arguments substituted ([droppable_ctors], which declines whenever
    the layout is in doubt).  Only a binder typed [TVar] is refined, and only
    to a type with no variable at its head. *)
and refine_binders env (scrut : Tir.atom) (brs : Tir.branch list) : unit =
  let note (b : Tir.var) ty =
    match b.Tir.v_ty, ty with
    | Tir.TVar _, Tir.TVar _ -> ()
    | Tir.TVar _, _ -> Hashtbl.replace env.binder_tys b.Tir.v_name ty
    | _ -> ()
  in
  let note_all vars tys =
    if List.length vars = List.length tys then List.iter2 note vars tys in
  match scrut with
  | Tir.AVar s ->
    let sty = match s.Tir.v_ty, Hashtbl.find_opt env.binder_tys s.Tir.v_name with
      | Tir.TVar _, Some ty -> ty
      | ty, _ -> ty in
    (match sty with
     | Tir.TTuple ts ->
       List.iter (fun (br : Tir.branch) ->
           if Tir_names.is_tuple_tag br.Tir.br_tag then note_all br.Tir.br_vars ts) brs
     | Tir.TCon _ ->
       (match droppable_ctors env sty with
        | None -> ()
        | Some ctors ->
          let short q = match String.rindex_opt q '.' with
            | Some i -> String.sub q (i + 1) (String.length q - i - 1)
            | None -> q in
          List.iter (fun (br : Tir.branch) ->
              match List.filter (fun (cn, _) ->
                  String.equal (short cn) (short br.Tir.br_tag)) ctors with
              | [ (_, ftys) ] -> note_all br.Tir.br_vars ftys
              | _ -> ()) brs)
     | _ -> ())
  | _ -> ()

(** [releaser ~k_table m] is a function giving the release of an owned value,
    and one giving, afterwards, the drop functions those releases call that
    [m] does not already define.  For the unwinding pads ({!Unwind}), whose
    values need not be of a type the program itself ever releases. *)
let releaser ~(k_table : Kind.table) (m : Tir.tir_module)
  : (Tir.var -> Tir.expr) * (unit -> Tir.fn_def list) =
  let env = { type_defs = m.Tir.tm_types;
              collision_set = Collision_set.compute m.Tir.tm_types; k_table;
              names = Hashtbl.create 32; dnames = Hashtbl.create 8; updates = Hashtbl.create 8; fns = []; ctr = 0;
              owned_locals = Hashtbl.create 1; clo_caps = Hashtbl.create 1;
              binder_tys = Hashtbl.create 1 } in
  let glue () =
    let defined = Hashtbl.create 256 in
    List.iter (fun f -> Hashtbl.replace defined f.Tir.fn_name ()) m.Tir.tm_fns;
    List.filter (fun f -> not (Hashtbl.mem defined f.Tir.fn_name)) (List.rev env.fns) in
  (drop_op env, glue)

(** Synthesize deep-drop functions and route bare aggregate drops through them.

    Runs AFTER Perceus (it rewrites the [EDecRC]s Perceus inserts) and BEFORE
    Escape (so a value flowing into a drop call is seen as escaping and is not
    stack-allocated behind the drop's back). *)
let run ?(k_table : Kind.table option) ?(borrow_map : Borrow.borrow_map option)
    (m : Tir.tir_module) : Tir.tir_module =
  let k_table = match k_table with Some t -> t | None -> Kind.of_module m in
  let collision_set = Collision_set.compute m.Tir.tm_types in
  let env = { type_defs = m.Tir.tm_types; collision_set; k_table;
              names = Hashtbl.create 32; dnames = Hashtbl.create 8; updates = Hashtbl.create 8; fns = []; ctr = 0;
              owned_locals = Hashtbl.create 64;
              clo_caps = Hashtbl.create 16;
              binder_tys = Hashtbl.create 16 } in
  (* Apply functions whose environment owns what it captured — see
     [owning_apply_fns] for why this gate is load-bearing rather than an
     optimisation. *)
  let owning = owning_apply_fns m in
  let try_thunks = try_thunk_apply_fns m in
  (* Apply fn -> the [$fvN] indices of its environment's unboxed-aggregate
     captures.  Each is a box the environment alone owns, whether or not it
     owns its heap captures ([rewrite_apply_clo_drop]'s [boxes]), so these are
     released under every environment, not just the [owning] ones. *)
  let clo_boxes = Hashtbl.create 16 in
  List.iter (function
      | Tir.TDClosure (clo, _ :: cap_tys) ->
        (match apply_name_of_clo clo, unboxed_capture_fields env cap_tys with
         | Some apply, (_ :: _ as idxs) -> Hashtbl.replace clo_boxes apply idxs
         | _ -> ())
      | _ -> ()) m.Tir.tm_types;
  let boxes_of apply =
    Option.value ~default:[] (Hashtbl.find_opt clo_boxes apply) in
  let module_fns = Hashtbl.create 256 in
  List.iter (fun f -> Hashtbl.replace module_fns f.Tir.fn_name ()) m.Tir.tm_fns;
  let fns = List.map (fun f -> fn_scope env @@ fun () ->
      (* The apply-function rewrite runs FIRST: it matches the raw
         [dec_rc $clo] / [dec_rc <self alias>] shapes Perceus spliced in, which
         the generic rewrite below would already have turned into calls.  The
         capture releases it inserts then go through that rewrite in turn, so a
         captured closure is itself deep-dropped. *)
      let body =
        let heap = Hashtbl.mem owning f.Tir.fn_name in
        let boxes = boxes_of f.Tir.fn_name in
        if f.Tir.fn_kind = Tir.FnApply && (heap || boxes <> [])
        then
          let eager = heap && Hashtbl.mem try_thunks f.Tir.fn_name in
          rewrite_apply_clo_drop ~module_fns ~heap ~eager ~boxes env f.Tir.fn_body
        else f.Tir.fn_body
      in
      Hashtbl.reset env.owned_locals;
      Hashtbl.reset env.clo_caps;
      Hashtbl.reset env.binder_tys;
      (* A parameter the borrow analysis did not mark borrowed is owned by the
         function: it is released in the function, not by the caller. *)
      (match borrow_map with
       | Some bm ->
         List.iteri (fun i (p : Tir.var) ->
             if not (Borrow.is_borrowed bm f.Tir.fn_name i)
                && not (String.equal p.Tir.v_name Tir_names.clo_param_name) then
               Hashtbl.replace env.owned_locals p.Tir.v_name ())
           f.Tir.fn_params
       | None -> ());
      { f with Tir.fn_body = rewrite env body }) m.Tir.tm_fns in
  (* Capture releases for closures dropped without being called.  An apply
     function releases its environment's captures when IT frees the
     environment ([rewrite_apply_clo_drop]); a closure released anywhere else
     -- dropped from a list, a record, a Vault, or never applied -- is a value
     of a function type, which names no layout, so that release freed the
     cell alone and leaked every capture
     (specs/progress/2026-10-05-dropped-closure-captures.md).  For each closure
     type whose environment OWNS its captures (the same [owning] gate, for the
     same reason: a borrowing environment's captures are released by its
     scope), [$clodrop$<clo>($clo)] loads and drops every capture.  The
     LLVM backend registers it with the runtime under the apply function's
     address, and a release of a function-typed value calls
     [march_clo_release], which runs it when that release frees the cell. *)
  let clo_drops =
    List.filter_map (function
        | Tir.TDClosure (clo, _ :: cap_tys) ->
          (match apply_name_of_clo clo with
           | Some apply when Hashtbl.mem owning apply || boxes_of apply <> [] ->
             fn_scope env @@ fun () ->
             let clo_var =
               { Tir.v_name = Tir_names.clo_param_name; v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr } in
             let heap = Hashtbl.mem owning apply in
             let boxes = boxes_of apply in
             (* Heap captures only when the environment owns them; an
                unboxed-aggregate capture's box always (see [clo_boxes]),
                loaded as its raw slot word so the release is a bare
                [EDecRC] of the cell. *)
             let caps = List.filter_map Fun.id
                 (List.mapi (fun i ty ->
                      let field = Tir_names.fv_field (i + 1) in
                      if heap && Kind.needs_rc_of env.k_table ty then
                        Some ({ Tir.v_name = Printf.sprintf "$cap%d" (i + 1); v_ty = ty; v_lin = Tir.Unr },
                              field)
                      else if List.mem (i + 1) boxes then
                        Some ({ Tir.v_name = Printf.sprintf "$cub%d" (i + 1);
                                v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr }, field)
                      else None) cap_tys) in
             if caps = [] then None
             else begin
               let rec chain = function
                 | [] -> Tir.ETuple []
                 | op :: rest -> Tir.ESeq (op, chain rest)
               in
               let releases = chain (List.map (fun (v, _) -> drop_op env v) caps) in
               let body = List.fold_right (fun (v, field) acc ->
                   Tir.ELet (v, Tir.EField (Tir.AVar clo_var, field), acc)) caps releases in
               Provenance.note_glue (Tir_names.clo_drop_fn_name clo) (Provenance.Glue_of_fn apply);
               Some { Tir.fn_name = Tir_names.clo_drop_fn_name clo; fn_params = [clo_var];
                      fn_ret_ty = Tir.TUnit; fn_body = body; fn_kind = Tir.FnNormal }
             end
           | _ -> None)
        | _ -> None) m.Tir.tm_types
  in
  (* State releases for actors that die.  The live actor's record is freed
     shallowly by the runtime (it is a record, released by its last pid
     reference), so every heap state field of an actor that was killed or
     stopped leaked (specs/progress/2026-10-06-killed-actor-state-leak.md).
     [$actordrop$<A>_Actor($a)] loads each state field that needs RC, stores
     an immediate over its slot (so nothing reading the dead record afterwards
     finds a freed pointer) and drops it.  The runtime runs it from the
     actor's green thread on a NORMAL exit only, after the loop and before the
     thread releases its own reference: on a crash or a stop taken inside a
     handler, the fields have been moved into that handler's locals and are
     not the record's to release.  A hot-reload actor keeps its state in a
     separately typed record a migration may replace, so it gets none: a
     wrong layout is worse than a leak. *)
  let actor_drops =
    List.filter_map (function
        | Tir.TDRecord (name, fields)
          when Tir_names.is_actor_struct_name name
            && not (List.mem_assoc Tir_names.actor_state_field fields) ->
          fn_scope env @@ fun () ->
          let a = { Tir.v_name = "$a"; v_ty = Tir.TCon (name, []); v_lin = Tir.Unr } in
          let owned = List.filter_map Fun.id (List.mapi (fun i (f, ty) ->
              if i >= 2 && Kind.needs_rc_of env.k_table ty then
                Some ({ Tir.v_name = "$s_" ^ f; v_ty = ty; v_lin = Tir.Unr }, f, i)
              else None) fields) in
          if owned = [] then None
          else begin
            let body = List.fold_right (fun (v, f, i) acc ->
                Tir.ELet (v, Tir.EField (Tir.AVar a, f),
                  Tir.ESeq (Tir.ESetField (Tir.AVar a, i, Tir.ALit (March_ast.Ast.LitInt 0)),
                    Tir.ESeq (drop_op env v, acc)))) owned (Tir.ETuple []) in
            Some { Tir.fn_name = Tir_names.actor_drop_fn_name name; fn_params = [a];
                   fn_ret_ty = Tir.TUnit; fn_body = body; fn_kind = Tir.FnNormal }
          end
        | _ -> None) m.Tir.tm_types
  in
  (* Deep drops for the records the program allocates.  A record released
     through an ERASED type (a lambda's [TVar] parameter, an element of a
     generic container's drop) is a bare [EDecRC] on a [TVar], which names no
     layout: the runtime freed the cell and leaked every heap field.  Each
     allocated record type that owns a heap field gets its [__drop$R..]
     here; [Dce] keeps it alive through the allocation, and the LLVM backend
     tags the record's shape with it and registers it with the runtime, which
     runs it from [march_decrc_erased]
     (specs/progress/2026-10-12-erased-record-shallow-release.md). *)
  let rec record_allocs (e : Tir.expr) : unit =
    match e with
    | Tir.ERecord fields ->
      ignore (drop_fn_for env (Tir.TRecord
        (List.sort (fun (a, _) (b, _) -> String.compare a b)
           (List.map (fun (n, a) -> (n, Tir_names.atom_ty a)) fields))))
    | Tir.EUpdate (Tir.AVar { Tir.v_ty = Tir.TRecord fs; _ }, _) ->
      ignore (drop_fn_for env (Tir.TRecord fs))
    | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> record_allocs a; record_allocs b
    | Tir.ELetRec (fds, body) ->
      List.iter (fun (fd : Tir.fn_def) -> record_allocs fd.Tir.fn_body) fds;
      record_allocs body
    | Tir.ECase (_, brs, d) ->
      List.iter (fun (br : Tir.branch) -> record_allocs br.Tir.br_body) brs;
      Option.iter record_allocs d
    | _ -> ()
  in
  List.iter (fun (f : Tir.fn_def) -> record_allocs f.Tir.fn_body) fns;
  (* A computed-once function's result is made immortal by running its deep
     drop under the runtime's marking pass ([march_module_let_value]), so that
     drop must exist even when the program never releases a value of the
     type itself. *)
  List.iter (fun (f : Tir.fn_def) ->
      if Tir_names.is_once_fn f.Tir.fn_name then ignore (drop_fn_for env f.Tir.fn_ret_ty)) fns;
  (* Synthesized bodies are built already-rewritten (drop_fn_for is called
     directly when emitting each field op), so they are appended as-is. *)
  { m with Tir.tm_fns = fns @ clo_drops @ actor_drops @ List.rev env.fns }
