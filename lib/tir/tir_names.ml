(** Tir_names — single home for cross-pass name contracts.

    The TIR pipeline (lower → mono → defun → known_call → join_points →
    borrow → perceus → llvm_emit / js_emit) agrees on a set of synthetic
    names and predicates BY CONVENTION: a producer pass mints a string and
    one or more consumer passes recognise it later, often by re-deriving
    the same substring/prefix/suffix test independently. Historically this
    drifted (see specs/analysis/2026-07-01-pipeline-deep-review.md §1 root
    cause 2, §7.1): [is_apply_fn] existed as two independently-typed copies
    (perceus.ml, llvm_emit.ml), the interface-mangle `$`-before-last-`.`
    predicate was duplicated the moment it was introduced (Wave 2 Task 1),
    and the `march_` runtime-prefix check had THREE aligned call sites plus
    one that briefly went stale (B9, a 6-vs-7-char off-by-one, fixed
    2026-07-01).

    This module is the ONE place each such contract is defined. Every
    producer and consumer listed below should call into here rather than
    re-literal the string or re-derive the predicate. This is a pure
    behavior-preserving move (Wave 3 Task 1): every function here was
    verified byte-identical against the code it replaces before conversion
    — see specs/plans/2026-07-03-wave3-chunk1-refactors.md Task 1 for the
    inventory requirements and gate evidence standard the conversion met.

    Naming convention across the whole scheme: every synthesized name here
    uses ['$'], which is unlexable in March surface syntax (the lexer has no
    '$' token), so no user identifier can ever collide with a synthetic one
    — see the synthetic-name catalogue in the deep-review doc §6. The sole
    exception is the double-underscore family ([__try_call], [__try_call_val],
    [__march_test_KEY__], [__march_setup__], [__march_setup_all__]), which ARE
    lexable and (per the deep-review doc) capturable in principle; that risk
    is out of scope for this pure-move chunk. *)

(* ── Tuples: "$TupleN" ──────────────────────────────────────────────────
   Producer: lib/tir/lower.ml's [pat_tag_and_subs] (PatTuple arm) mints the
   branch tag for a tuple pattern as ["$Tuple" ^ string_of_int arity].
   Consumer: lib/tir/js_emit.ml's tuple-case detector treats any branch tag
   with this 6-char prefix as a tuple case (type info may be erased after
   Mono, so the branch tag is the only signal left). llvm_emit.ml does NOT
   string-match this prefix anywhere — tuple ECase branches are identified
   there by the scrutinee's static [TTuple] type instead (see [pat_tag_and_subs]'s
   own doc comment cross-referencing llvm_emit's [emit_case] decoder), so
   there is no llvm_emit consumer to convert for this one. *)

(* ── Payload-atom cells ──────────────────────────────────────────────────
   Every atom has the one type [Atom].  A nullary atom ([:none]) is an
   immediate: its FNV hash with bit 0 forced to 1 ([Llvm_ctx.atom_hash]), so it
   is always odd.  A payload atom ([:ok(7)]) is a heap cell, so its value is an
   even pointer; any consumer of an [Atom] tells the two apart by bit 0, the
   same test the uniform-slot law uses for immediates vs pointers.

   [lower_expr] builds a payload atom as
   [EAlloc (TCon (atom_cell_ctor, []), LitAtom name :: LitInt n :: payload)],
   so the TIR argument count IS the cell's slot count:
     slot 0  the atom's hash (raw, odd)
     slot 1  metadata: [n] in the low 8 bits, then 4 bits per payload field
             naming its static kind for show/== (the [LitInt n] placeholder is
             rewritten by codegen, which knows the post-mono types)
     slot 2… the payload, in uniform (erased-slot) representation.
   The header tag is the runtime's MARCH_ATOM_TAG.  A pattern [:ok(n)] keeps
   the atom's name as its branch tag (lowercase, so it never collides with a
   constructor or tuple tag) and binds payload slot i to field i+2.

   [Atom] is reference counted like [String]: a nullary atom is odd, so every
   RC entry point skips it, and a payload cell is freed by its last release
   (the runtime destructor releases its payload slots).  FBIP reuse and TRMC
   skip [atom_cell_ctor] allocations, whose layout is not a constructor's. *)
let atom_cell_ctor = "$Atom"

(** True if [tcon_name] is the payload-atom cell constructor. *)
let is_atom_cell (tcon_name : string) : bool = String.equal tcon_name atom_cell_ctor

(** Slot index of payload field [i] in a payload-atom cell. *)
let atom_cell_payload_slot (i : int) : int = i + 2

(** Branch tag of a payload-atom pattern [:name(p, ...)]: ["$Atom.name"].  The
    prefix keeps it apart from a constructor of the same spelling ([:Tag(x)]
    vs [Tag(x)]), and its last dot-segment is still the atom's name for
    consumers that strip a qualifier (the JS backend's [bare_ctor]).  A nullary
    atom pattern keeps its [":name"] literal tag. *)
let atom_payload_tag_prefix = "$Atom."
let atom_payload_tag (name : string) : string = atom_payload_tag_prefix ^ name

(** [Some name] if [tag] is a payload-atom branch tag. *)
let atom_payload_tag_name (tag : string) : string option =
  let pl = String.length atom_payload_tag_prefix in
  if String.length tag > pl && String.sub tag 0 pl = atom_payload_tag_prefix
  then Some (String.sub tag pl (String.length tag - pl))
  else None

(** Branch tag for an N-element tuple pattern, e.g. [tuple_tag 2 = "$Tuple2"]. *)
let tuple_tag (arity : int) : string = Printf.sprintf "$Tuple%d" arity

(** True if [tag] is a tuple branch tag ("$TupleN"). Mirrors js_emit.ml's
    inline check (`String.length t >= 6 && String.sub t 0 6 = "$Tuple"`);
    matches the 6-char prefix only, tolerant of any arity suffix. *)
let is_tuple_tag (tag : string) : bool =
  String.length tag >= 6 && String.sub tag 0 6 = "$Tuple"

(* ── "$fvN"-named fields ─────────────────────────────────────────────────
   Two independent producers share this exact string format (same decoder
   downstream treats both uniformly, so one name/predicate pair covers
   both):
     - lib/tir/defun.ml mints closure struct fields named ["$fv" ^
       string_of_int i] (1-based: field 0 is the fn pointer, fv1.. are the
       captured free variables) when lifting a lambda.
     - lib/tir/lower.ml mints the SAME format (0-based this time: $fv0,
       $fv1, ...) for tuple-destructure `let (a, b) = rhs` field access.
   Consumers (all previously independent, byte-identical, 3-char-prefix
   checks): lib/tir/llvm_emit.ml's [ELet]-peephole for closure FV loads
   (`has_fv_field`) and its [EField] evaluator arm; lib/tir/js_emit.ml's
   [EField] emitter (translates "$fvN" to the JS closure struct's "_N").
   These consumers don't distinguish the two producers — both decode "$fvN"
   the same way (load struct field N) — so the shared name here just takes
   an int index whose 0-vs-1-basing is entirely up to the caller. *)

(** Field name for "$fv" ^ [i], e.g. [fv_field 1 = "$fv1"]. Whether [i] is
    0- or 1-based is a producer-side convention (defun.ml's closure fields
    are 1-based; lower.ml's tuple-destructure fields are 0-based) — this
    helper just formats whatever index it's given. *)
let fv_field (i : int) : string = Printf.sprintf "$fv%d" i

(** True if [name] is a closure free-variable field ("$fvN"). Mirrors the
    three previously-independent inline checks
    (`String.length n > 3 && String.sub n 0 3 = "$fv"`). *)
let is_fv_field (name : string) : bool =
  String.length name > 3 && String.sub name 0 3 = "$fv"

(** Parse the index out of a closure free-variable field name, e.g.
    [fv_field_index "$fv3" = 3]. Only valid when [is_fv_field name]; mirrors
    the parse done inline at both the llvm_emit.ml and js_emit.ml consumer
    sites (`int_of_string (String.sub name 3 ...)`). *)
let fv_field_index (name : string) : int =
  int_of_string (String.sub name 3 (String.length name - 3))

(* ── Closure struct type names: "$Clo_<fn>$<uid>" ───────────────────────
   Producer: lib/tir/defun.ml mints both the closure struct's TCon name
   (["$Clo_" ^ fn_name ^ "$" ^ uid]) and its apply-wrapper fn name (see
   [apply_fn_name] below) at lambda-lifting time.
   Consumer: lib/tir/borrow.ml's [is_clo_struct] (previously inline) checks
   a TCon name for this prefix to distinguish a closure allocation from an
   ordinary constructor allocation, for FV-borrow classification. *)

(** Prefix shared by every defunctionalized closure struct's TCon name. *)
let clo_struct_prefix = "$Clo_"

(** True if [tcon_name] names a closure struct type ("$Clo_..."). Mirrors
    borrow.ml's inline check
    (`String.length n >= 5 && String.sub n 0 5 = "$Clo_"`). *)
let is_clo_struct (tcon_name : string) : bool =
  String.length tcon_name >= 5 && String.sub tcon_name 0 5 = clo_struct_prefix

(** Name of the capture-release function [Drop.run] synthesizes for closure
    struct [clo] ("$clodrop$$Clo_f$7"): it releases every capture of an
    environment that is being freed.  The runtime calls it, looked up by the
    closure's apply function, when a closure released WITHOUT being called
    dies ([march_clo_release]); nothing in TIR calls it, so [Dce] keeps it
    alive through the closure's allocation sites instead.
    The name embeds [clo], and so the global lambda counter, and must start
    with '$' like every other counter-derived name ([$lam<n>], [$jp<n>]):
    tooling that diffs hot-reload manifests (forge's deploy plan,
    forge/test/test_hcr_manifest_diff.ml) treats a leading '$' as "generated,
    may be renumbered by any edit"; as "__clodrop$" a one-line edit showed up
    as user functions removed. *)
let clo_drop_fn_prefix = "$clodrop$"
let clo_drop_fn_name (clo : string) : string = clo_drop_fn_prefix ^ clo

(** Name of the state-release function [Drop.run] synthesizes for actor
    struct [actor] ("$actordrop$Counter_Actor"): it releases every heap state
    field of an actor whose green thread is exiting normally.  The runtime
    record free is shallow, so a dead actor's state used to leak
    (specs/progress/2026-10-06-killed-actor-state-leak.md).  Like
    [clo_drop_fn_name], the runtime calls it, looked up by field 0 (the
    dispatch function), and [Dce] keeps it alive through the actor's
    allocation sites. *)
let actor_drop_fn_prefix = "$actordrop$"
let actor_drop_fn_name (actor : string) : string = actor_drop_fn_prefix ^ actor

(* ── Closure apply wrappers: "<fn>$apply$<uid>" ─────────────────────────
   Producer: lib/tir/defun.ml mints the apply-wrapper fn name as
   [Printf.sprintf "%s$apply$%d" fn.fn_name lam.lam_uid].
   Consumers: lib/tir/perceus.ml and lib/tir/llvm_emit.ml each had their own
   copy of [is_apply_fn] (perceus.ml:246, llvm_emit.ml:457 pre-move).

   DIFF VERDICT (Wave 3 Task 1, per the plan's mandated check): the two
   copies were read side-by-side and are BYTE-IDENTICAL — same substring
   scanner, same "$apply$" marker, same recursive [scan] helper, same
   guard. This is a case of duplicated-but-NOT-diverged code (unlike the
   [needs_rc] divergence flagged for Task 2), so unifying them here is a
   safe pure move, not a behavior change. Both former call sites are
   pointed at this single definition. *)

(** True for a defunctionalized closure apply wrapper ("<fn>$apply$<uid>").

    These are dispatched indirectly through a closure struct whose
    fn-pointer is type-erased, so all wrappers for a given source
    `(a) -> b` MUST share one calling convention: the generic ptr ABI
    (scalar results tagged via the i64->ptr coercion; heap pointers pass
    through unchanged; every call site reads the result as ptr). An apply
    function's first parameter is also always the closure struct
    ([$clo]); the closure-apply ABI CONSUMES that argument (ownership
    transfers to the callee) — this must override any borrow-map
    classification of the [$clo] slot in perceus.ml. *)
let is_apply_fn (name : string) : bool =
  let marker = "$apply$" in
  let nl = String.length name and ml = String.length marker in
  let rec scan i =
    i + ml <= nl && (String.sub name i ml = marker || scan (i + 1))
  in
  nl >= ml && scan 0

(** The closure struct's TCon name for a lifted lambda, e.g.
    [clo_struct_name ~fn_name:"foo" ~lam_uid:"3_Main_g" = "$Clo_foo$3_Main_g"]. Mirrors
    defun.ml's inline [Printf.sprintf "$Clo_%s$%d" fn_name lam_uid]. *)
let clo_struct_name ~(fn_name : string) ~(lam_uid : string) : string =
  Printf.sprintf "$Clo_%s$%s" fn_name lam_uid

(** The apply-wrapper fn name for a lifted lambda, e.g.
    [apply_fn_name ~fn_name:"foo" ~lam_uid:"3_Main_g" = "foo$apply$3_Main_g"]. Mirrors
    defun.ml's inline [Printf.sprintf "%s$apply$%d" fn_name lam_uid]. *)
let apply_fn_name ~(fn_name : string) ~(lam_uid : string) : string =
  Printf.sprintf "%s$apply$%s" fn_name lam_uid

(** Are the fresh-name counters of the passes after lowering numbered per
    function?  (specs/progress/2026-12-21-tir-counters-per-function.md)

    Off (the default, and every release build): each of those passes numbers
    its names in one sequence over the module, exactly as before the switch
    existed, so a release build's IR is the bytes it always was.

    On (the driver sets it for a non-release native build): Perceus's [$rc_],
    Drop's [$d…]/[$c…], [Join_points]'s [$jp], NativeArray fusion's
    [$nafuse_], the authority passes' [$hop_]/[$grant_] and the inliner's
    [_i<n>] restart in every function, so editing one function's body does not
    rename another function's temporaries: the precondition for caching a
    unit's object under its IR text.

    The driver sets it before the first pass runs and nothing else writes it,
    so one module is never numbered half each way. *)
let fn_local_counters : bool ref = ref false

(** Run [f] as the body of one function, for the counter read by [get] and
    written by [set].  With [fn_local_counters] off this is [f ()] and nothing
    else.  With it on, the counter is 0 on entry and gets its previous value
    back on exit, so scopes nest: a function generated in the middle of
    another (Drop builds a child type's drop function while building its
    parent's) neither sees nor consumes the enclosing function's numbers. *)
let fn_counter_scope_gen ~(get : unit -> int) ~(set : int -> unit) (f : unit -> 'a) : 'a =
  if not !fn_local_counters then f ()
  else begin
    let saved = get () in
    set 0;
    Fun.protect ~finally:(fun () -> set saved) f
  end

let fn_counter_scope (ctr : int ref) (f : unit -> 'a) : 'a =
  fn_counter_scope_gen ~get:(fun () -> !ctr) ~set:(fun n -> ctr := n) f

(** As [fn_counter_scope], for a pass that visits a function more than once
    (a fixpoint over the module): the function named [fn_name] continues from
    the count [tbl] holds for it (0 the first time), and [tbl] gets the new
    count afterwards.  [f ()] and nothing else with the switch off. *)
let fn_counter_resume (tbl : (string, int) Hashtbl.t) (ctr : int ref)
    (fn_name : string) (f : unit -> 'a) : 'a =
  if not !fn_local_counters then f ()
  else begin
    let saved = !ctr in
    ctr := Option.value ~default:0 (Hashtbl.find_opt tbl fn_name);
    Fun.protect
      ~finally:(fun () -> Hashtbl.replace tbl fn_name !ctr; ctr := saved) f
  end

(** An order on variable names that does not move when a function's
    compiler-minted names are renumbered: a name is its stem and a trailing
    decimal counter, and names compare by stem ([String.compare]) and then
    by the counter as a NUMBER.  A pass that must put names in some order
    (Perceus's cross-branch releases) uses this instead of string order,
    under which [$f10] sorts before [$f9], so the result depended on where
    the counter happened to stand.  Counters are minted in increasing order,
    so for one stem this is minting order whatever the numbering.  For names
    without a counter it is [String.compare]. *)
let compare_minted_order (a : string) (b : string) : int =
  (* [name] = stem ^ trailing decimal counter (possibly none). *)
  let split (s : string) : string * int option =
    let n = String.length s in
    let rec start i = if i > 0 && s.[i - 1] >= '0' && s.[i - 1] <= '9' then start (i - 1) else i in
    let d = start n in
    (* More than 15 digits is not a counter; keep it in the stem. *)
    if d = n || n - d > 15 then (s, None)
    else (String.sub s 0 d, Some (int_of_string (String.sub s d (n - d))))
  in
  (* By stem, then counter (none first), then the spelling ([$f07] / [$f7]):
     a total order, as [List.sort] requires. *)
  let (sa, na) = split a and (sb, nb) = split b in
  match String.compare sa sb with
  | 0 -> (match compare na nb with 0 -> String.compare a b | c -> c)
  | c -> c

(** A lambda's uid (B1, specs/plans/incremental-codegen-cas-plan.md §14):
    the ordinal [k] of the lambda among those of its top-level host fn, in
    defun's traversal order, then the host spelled with ['_'] for every
    ['$'] and ['.'] ([structural_tag]).  ["0_List_map_Int"] for the first
    lambda of [List.map$Int].  The uid contains no ['$'], so
    [Drop.apply_name_of_clo] can still split a closure struct's name at its
    last ['$'], and no ['.']: about sixty name consumers take the text after
    a name's last ['.'] as its short name or its module, and a uid ending
    in [.main] made the entry thunk call a lambda.  ['_'] is the one other
    character [Llvm_ctx.llvm_name] passes through unchanged (it rewrites
    everything outside [a-zA-Z0-9_.$], and not at every reference).  Two
    hosts that differ only in ['$'] vs ['.'] vs ['_'] at the same position
    would share a tag; a lower-case module segment is impossible, so this
    needs a function literally named like a mangled sibling, and the result
    is a duplicate-symbol link error, never a silent mis-bind.
    Structural: an edit to another function never renumbers it, which is
    what lets a cached object keep binding to the right apply symbol. *)
let structural_tag (s : string) : string =
  String.map (fun c -> if c = '$' || c = '.' then '_' else c) s

let lam_uid ~(host : string) (k : int) : string =
  Printf.sprintf "%d_%s" k (structural_tag host)

(** Inverse of [apply_fn_name]'s prefix: ["go$apply$3621"] → [Some "go"];
    [None] when [name] is not an apply-fn name.  Splits at the FIRST
    ["$apply$"] marker — the [fn_name] half is the lambda's source-level
    name as bound by defun's recursive self-binding ([add_self_binding]
    emits [let fn_name = $clo]), which is exactly what a caller needs to
    recognise a self-call through the closure: inside [go$apply$3621] an
    [ECallPtr] whose callee variable is named [go] dispatches back to this
    very function.  Used by llvm_emit's Float temp-box releases to keep a
    self-tail-call free of post-call instructions (which would defeat
    LLVM's tail-call elimination and turn an O(1)-stack loop into O(n)
    frames — a measured stack overflow at 20k depth). *)
let apply_fn_base (name : string) : string option =
  let marker = "$apply$" in
  let nl = String.length name and ml = String.length marker in
  let rec scan i =
    if i + ml > nl then None
    else if String.sub name i ml = marker then Some (String.sub name 0 i)
    else scan (i + 1)
  in
  scan 0

(* ── Closure-struct parameter name: "$clo" ──────────────────────────────
   Producer: lib/tir/defun.ml binds every apply-wrapper's first parameter
   to this fixed name (the opaque pointer to the closure struct itself).
   Consumer: lib/tir/perceus.ml's [collect_closure_fvs] checks a fn's first
   parameter name against this constant to recognise an apply function (an
   independent signal from [is_apply_fn], checked against the PARAMETER,
   not the function name). *)

(** Fixed parameter name for the closure-struct pointer in an apply
    wrapper's parameter list (always parameter 0). *)
let clo_param_name = "$clo"

(* ── Try-call thunks: "__try_call" / "__try_call_val" ───────────────────
   Producer: these are compiler builtins registered directly in
   lib/typecheck/typecheck.ml and lib/eval/eval.ml (not synthesized by a
   TIR pass) — user code calls them by name, e.g. `__try_call(fn _ -> ...)`.
   Consumer: lib/tir/borrow.ml's [is_try] recognises the thunk argument as
   consumed-and-freed locally (not an escape). *)

(** True if [fn_name] names the try-call builtin family ("__try_call" /
    "__try_call_val"). Mirrors borrow.ml's inline
    [String.equal f "__try_call" || String.equal f "__try_call_val"]. *)
let is_try_call (fn_name : string) : bool =
  String.equal fn_name "__try_call" || String.equal fn_name "__try_call_val"

(* ── Interface-impl mangling: "Iface$Ty.method[$Spec]" ──────────────────
   Producer: the interface-impl-method mangled name ("Iface$Ty.method") is
   built where DImpl declarations are lowered (outside lib/tir's grep
   surface for this task — the mangling convention is documented, not
   re-derived, here); lib/tir/mono.ml further specializes an already-
   mangled generic impl by appending a second "$"-separated suffix (e.g.
   "Show$List.show" + [List(Int)] -> "Show$List.show$List_Int") — see
   mono.ml's [enqueue_specialized_impl] comment, which explicitly notes
   "no shared Tir_names-style helper exists yet — that's Wave 3".
   Consumer: lib/tir/llvm_emit.ml's [emit_module] (building [unqualified_fns])
   and [fail_if_unresolved_iface_method] each independently computed "is
   there a '$' before the LAST '.'?" to detect an interface-impl-mangled
   name and exclude/report it (Wave 2 Task 1 defense-in-depth for the
   println-of-list miscompile). Both copies were byte-identical:
   [match String.index_opt name '$' with Some j -> j < i | None -> false]
   where [i] is the position of [String.rindex_opt name '.']. *)

(** True if [name] is an interface-impl-mangled name — i.e. contains a
    ['$'] before its LAST ['.'] (an ordinary qualified name like
    "Crypto.base64_encode" or "App.Core.b" never contains ['$'], so those
    are unaffected). Deliberately FALSE for names with no '.' at all, and
    FALSE for a `$` that appears only after the last '.' (e.g.
    "List.map$Int" — a specialized ordinary generic fn, not an interface
    impl). Mirrors the two byte-identical inline copies in llvm_emit.ml. *)
let is_iface_mangled (name : string) : bool =
  match String.rindex_opt name '.' with
  | None -> false
  | Some i ->
    (match String.index_opt name '$' with
     | Some j -> j < i
     | None -> false)

(** Build an interface-impl mangled name: [iface_mangle ~iface:"Show"
    ~ty:"List" ~meth:"show" = "Show$List.show"]. Mirrors the producer-side
    convention documented above (the sprintf pattern
    [Printf.sprintf "%s$%s.%s" iface ty meth]). Provided so future
    producers don't re-derive the format string; not yet substituted at
    the producer site (outside this task's grep surface). *)
let iface_mangle ~(iface : string) ~(ty : string) ~(meth : string) : string =
  Printf.sprintf "%s$%s.%s" iface ty meth

(* ── Specialization-suffix mangling: "base$mangled_ty[$mangled_ty...]" ──
   Producer: lib/tir/mono.ml's [mangle_name] appends a "$"-separated
   mangled-type suffix to a base name at monomorphization time, e.g. an
   ordinary generic fn "map" called at [Int] becomes "map$Int"; a
   multi-arg specialization joins each mangled type with its own "$"
   (e.g. "map$Int$Bool"). The SAME helper is also used to build the
   second-order suffix on an already-interface-mangled impl name (W2's
   example: "Show$List.show" + [List(Int)] -> "Show$List.show$List_Int",
   see mono.ml's [enqueue_specialized_impl]) — mono.ml computes the
   type-specific [mangled_ty] string itself (via its own [mangle_ty],
   which stays in mono.ml: it is a monomorphization-specific algorithm,
   not a name CONTRACT another pass needs to recognise) and this helper
   only owns the shared "glue a '$' between base and suffix" contract.
   mono.ml's comment used to read "no shared Tir_names-style helper exists
   yet — that's Wave 3"; this is that helper. *)

(** [specialize_mangle base mangled_ty] appends a "$"-separated
    specialization suffix to [base], e.g. [specialize_mangle "map" "Int" =
    "map$Int"]. [mangled_ty] is caller-computed (mono.ml's [mangle_ty]/
    [String.concat "$"] over multiple type args) — this helper only owns
    the separator convention, not the type-to-string algorithm.

    Why this can NEVER trip [is_iface_mangled]: that predicate looks for a
    ['$'] BEFORE the name's LAST ['.']. [base] here is either a bare
    generic-fn name with no '.' at all (e.g. "map"), or an
    ALREADY-[iface_mangle]-produced name like "Show$List.show" whose own
    ['.'] is the mangle's method-separator — appending "$List_Int" AFTER
    that '.' only ever adds a ['$'] AFTER the last '.', which
    [is_iface_mangled] explicitly treats as the "ordinary specialized
    generic fn" case (its own doc comment's "List.map$Int" example is
    exactly this shape). In neither case does [specialize_mangle] ever
    introduce a '.' or move a '$' to before an existing '.', so a name this
    helper produces is is-iface-mangled if and only if [base] already was —
    specialization is transparent to that predicate by construction. *)
let specialize_mangle (base : string) (mangled_ty : string) : string =
  base ^ "$" ^ mangled_ty

(** [strip_specialization_suffix name] inverts [specialize_mangle]/
    [mangle_name]'s "$"-suffix convention: it strips the specialization
    suffix (and any interface-impl second-order suffix appended the same
    way) to recover the base name a purity/effect table would have an
    entry for.

    Rule, mirroring [is_iface_mangled]'s own last-'.' scan: find the LAST
    ['.'] in [name] (or the start of the string if there is none); the
    specialization separator is the FIRST ['$'] at-or-after that position.
    Truncate there. A ['$'] that lands BEFORE the last '.' is part of an
    interface-impl mangle (e.g. "Show$List.show") and is therefore part of
    the base name, not a specialization suffix — left untouched.

      - ["println$String"]        -> ["println"]           (no '.'; first
        '$' at position 0 is the separator)
      - ["List.map$Int"]          -> ["List.map"]           ('$' after the
        last '.')
      - ["Show$List.show$Int"]    -> ["Show$List.show"]     (the FIRST '$'
        is before the last '.', so it is skipped; the SECOND '$', after
        the last '.', is the separator)
      - ["map"] (no '$' at all)   -> ["map"]                (unchanged)

    This is a total, deterministic string operation — every input has a
    well-defined answer under this rule, so there is no "ambiguous" case
    to reject. Conservatism belongs to the CALLER (e.g. [Purity]): match
    against the stripped base, and if the base is not recognised, treat
    the name as impure rather than assuming purity. *)
let strip_specialization_suffix (name : string) : string =
  let len = String.length name in
  let search_start =
    match String.rindex_opt name '.' with
    | Some i -> i + 1
    | None -> 0
  in
  let rec find_dollar i =
    if i >= len then None
    else if name.[i] = '$' then Some i
    else find_dollar (i + 1)
  in
  match find_dollar search_start with
  | Some j -> String.sub name 0 j
  | None -> name

(* ── Builtin-shadowing user fns: "name$u" ───────────────────────────────
   Producer: lib/tir/lower.ml's [lower_module] (the definition) and
   [Lower_state.resolve_use_alias] (every reference that resolves to it).
   An entry-module top-level fn keeps its bare name in TIR, so one named like
   a builtin with its own C symbol (`fn file_read`) was indistinguishable from
   the builtin and codegen emitted it AS that symbol (`@march_file_read`,
   a clang redefinition).  It is lowered as "name$u" instead.  The same
   suffix [Llvm_builtins.user_symbol_of] gives a user fn named like a libc
   symbol at emission; both mean "the user's fn, not the C one".  A `$` is
   unlexable in March source, so no user name can collide with it, and
   [strip_specialization_suffix] maps it back to the bare name, which
   consumers that match by base name (exports, contracts) rely on.

   The same rename covers the other ways a user definition and a stdlib one
   came out as ONE TIR symbol (specs/progress/2026-11-10-user-stdlib-name-collisions.md):
   a user fn named like an interface method (`show` -> `show$u`, so mono never
   has to guess from argument types whether a `show` call means the user's fn
   or the Show method), and a fn of an entry-file module named like a stdlib
   module (`List.sum_int` -> `List.sum_int$u`, so the stdlib's `List.sum_int`
   keeps its own symbol).  [Lower.lower_module] decides which names; the table
   is [Lower_state._entry_builtin_shadows]. *)

(** [builtin_shadow_name "file_read" = "file_read$u"]. *)
let builtin_shadow_name (name : string) : string = name ^ "$u"

(** Inverse of [builtin_shadow_name] on a name that may or may not carry the
    suffix: [unshadow_name "List.eq$u" = "List.eq"], identity otherwise. *)
let unshadow_name (name : string) : string =
  let n = String.length name in
  if n > 2 && String.sub name (n - 2) 2 = "$u" then String.sub name 0 (n - 2)
  else name

(* ── Default-argument mangling: "base$N" ────────────────────────────────
   Producer: lib/desugar/desugar.ml's [expand_defaults_decl] mints, for a
   fn with default params, a full-arity mangled decl ["%s$%d" name
   n_total] plus one short-arity mangled decl per default-arity prefix
   (same format, [this_arity] in place of [n_total]). NOTE: march_desugar
   cannot depend on march_tir (march_tir already depends on march_desugar
   transitively via march_modules — lib/tir/lower.ml calls
   [March_desugar.Desugar.desugar_module] for lazy stdlib lowering, so the
   reverse edge would be a build cycle). [default_arg_mangle] is provided
   here as the documented format for any FUTURE producer that lives inside
   lib/tir, but desugar.ml's existing inline [Printf.sprintf "%s$%d" ...]
   was NOT converted to call it this chunk — that would require moving
   the mangling scheme itself, not just a caller.
   Consumer: lib/tir/lower.ml's [build_default_dispatch] parses these back
   to build the dispatch table consulted when lowering an [Ast.EApp]
   callee — this side IS converted (same library, no cycle). *)

(** Build a default-arg mangled name: [default_arg_mangle "greet" 2 =
    "greet$2"]. Mirrors desugar.ml's inline [Printf.sprintf "%s$%d" name
    arity] (used for both the full-arity and each short-arity decl); not
    yet called from desugar.ml itself — see the cross-library note above. *)
let default_arg_mangle (base : string) (arity : int) : string =
  Printf.sprintf "%s$%d" base arity

(** Parse a default-arg mangled name back into [(base, arity)], e.g.
    [parse_default_arg "greet$2" = Some ("greet", 2)]. Returns [None] if
    there is no ['$'], the ['$'] is at position 0 (empty base — mirrors
    the [dollar_pos > 0] guard at the lower.ml consumer site), or the
    suffix after ['$'] doesn't parse as an int. Uses the LAST ['$'] (mirrors
    lower.ml's [String.rindex_opt name '$'] — the mangled name itself
    never contains another ['$'], but this matches the exact scan
    direction used at the consumer site). *)
let parse_default_arg (name : string) : (string * int) option =
  match String.rindex_opt name '$' with
  | Some dollar_pos when dollar_pos > 0 ->
    let base = String.sub name 0 dollar_pos in
    let suffix = String.sub name (dollar_pos + 1) (String.length name - dollar_pos - 1) in
    (match int_of_string_opt suffix with
     | Some arity -> Some (base, arity)
     | None -> None)
  | _ -> None

(* ── Actor codegen: type/fn suffixes + field-sort prefixes ──────────────
   Producer: lib/tir/lower.ml's [lower_actor] mints, for an actor [Name]:
     - types  "Name_Msg" (message variant), "Name_Actor" (struct),
       "Name_State" (hot-reload-mode state record)
     - fns    "Name_<Handler>" (one per handler), "Name_dispatch",
       "Name_spawn"
     - fields "$d_dispatch", "$e_alive", "$f_state" (hot-reload only) on
       the "Name_Actor" struct — prefixed so that ALPHABETICAL SORT ($d <
       $e < $f < any letter) matches both the struct's alloc/reuse arg
       order (lower.ml) and the C RUNTIME'S HARDCODED WORD INDICES: the
       runtime reads the dispatch pointer at a[2] and the alive flag at
       a[3] (a[4] = state ptr in hot-reload mode) — see lower.ml's
       [lower_actor] doc comment. Changing these three field names, or any
       name that would alphabetically re-sort between them, breaks the
       runtime's hardcoded offsets.
   Consumers: lib/tir/llvm_emit.ml checks the "_Actor" / "_dispatch"
   suffixes at three independent sites (EAlloc HCR dispatch-slot wiring,
   [emit_fn]'s visibility-prefix decision, [emit_module]'s
   [is_actor_dispatch_fn] for hot-reload NAME_ID interning) — all three
   were byte-identical [ends_with] suffix checks before this move. *)

(** Suffix for an actor's message variant type name ("Name" -> "Name_Msg"). *)
let actor_msg_suffix = "_Msg"

(** Suffix for an actor's struct type name ("Name" -> "Name_Actor"). *)
let actor_struct_suffix = "_Actor"

(** Suffix for an actor's hot-reload-mode state record type name
    ("Name" -> "Name_State"). *)
let actor_state_suffix = "_State"

(** Suffix for an actor's dispatch fn name ("Name" -> "Name_dispatch"). *)
let actor_dispatch_suffix = "_dispatch"

(** Suffix for an actor's spawn fn name ("Name" -> "Name_spawn"). *)
let actor_spawn_suffix = "_spawn"

(** The declared (bare) name an actor REFERENCE denotes.  Every actor's glue
    ([Name_spawn], [Name_dispatch], [Name_Msg], ...) is minted from its bare
    declared name, including an actor nested in a module (lower.ml's DMod
    DActor arm: the spawn symbol and the HCR manifest assert the short
    spelling), and [Lower_state._actor_mailboxes] is keyed the same way.  A
    reference from outside the declaring module is module-qualified
    ([spawn(Inner.Box)], a supervise field [c : Inner.Box]), so the qualifier
    must be dropped before a glue name is built from it, or the call names
    an [Inner.Box_spawn] that no definition provides (undefined symbol at
    link time).  "Inner.Box" -> "Box"; "Box" -> "Box".  Two actors that
    share a bare name never reach here under it: desugar renames the nested
    ones first ([Desugar_actor_names]: [A.Box] -> [A.A__Box]), so the bare
    glue name stays unique. *)
let actor_decl_name (ref_name : string) : string =
  match String.rindex_opt ref_name '.' with
  | Some i -> String.sub ref_name (i + 1) (String.length ref_name - i - 1)
  | None -> ref_name

(** The spawn fn an actor reference calls: "Inner.Box" -> "Box_spawn". *)
let actor_spawn_fn_name (ref_name : string) : string =
  actor_decl_name ref_name ^ actor_spawn_suffix

(** Actor struct field name for the dispatch-fn pointer slot (field 0).
    C-runtime word index: a[2]. MUST alphabetically sort before
    [actor_alive_field] and [actor_state_field] — see module doc above. *)
let actor_dispatch_field = "$d_dispatch"

(** Actor struct field name for the alive flag (field 1). C-runtime word
    index: a[3]. MUST alphabetically sort between [actor_dispatch_field]
    and [actor_state_field] — see module doc above. *)
let actor_alive_field = "$e_alive"

(** Actor struct field name for the hot-reload state-record pointer (field
    2, hot-reload mode only). C-runtime word index: a[4]. MUST
    alphabetically sort after [actor_alive_field] — see module doc above. *)
let actor_state_field = "$f_state"

(** Name of every actor handler fn's implicit first parameter: the actor
    struct itself, which is also the actor's Pid at the ABI. Producer:
    [Lower_actor] (marks it [Lin], so no RC op ever touches it directly).
    Consumer: [Perceus_core]'s borrowed-binding rule, which treats a binding
    that ALIASES this parameter -- the handler's [self] -- as borrowed: a
    consuming use dups it and scope exit does not drop it, because the
    reference belongs to the scheduler that dispatched the handler, not to
    the handler body. *)
let actor_param = "$actor"

(** Under [--hot-reload] an actor's state lives in a separate record and each
    handler loads it as this variable ([let $f_state_v = $actor.$f_state]),
    then loads the state fields out of it.  Producer: [Lower_actor].
    Consumer: [Perceus_core.is_actor_move_source]. *)
let actor_state_ptr_var = "$f_state_v"

(** Name the handler body sees its own pid under ([self]). Bound by
    [Lower_actor] to an alias of [actor_param]. *)
let actor_self_binder = "self"

(** True if [fn_name] ends in the actor-struct-type suffix ("...( _Actor")
    — used at TCon-name granularity, e.g. checking [alloc_type_name].
    Mirrors llvm_emit.ml's inline EAlloc HCR-wiring check. *)
let is_actor_struct_name (tcon_name : string) : bool =
  let sfx = actor_struct_suffix in
  let nl = String.length tcon_name and sl = String.length sfx in
  nl > sl && String.sub tcon_name (nl - sl) sl = sfx

(** True if [tcon_name] ends in the hot-reload actor-state-record suffix
    ("..._State").  Only a stamping heuristic, consulted only under
    --hot-reload: a user record that happens to end in "_State" matches
    too, which costs one shape stamp and is otherwise harmless (its shape
    is stamped from its own fields). *)
let is_actor_state_name (tcon_name : string) : bool =
  let sfx = actor_state_suffix in
  let nl = String.length tcon_name and sl = String.length sfx in
  nl > sl && String.sub tcon_name (nl - sl) sl = sfx

(** True if [tcon_name] ends in the actor-message-variant suffix ("..._Msg")
    — used at TCon-name granularity to identify a [<Actor>_Msg] variant type.

    Finding-19 memory-safety fix: an actor's message variant type is FORCED to
    the [Boxed] representation (heap cell with a constructor tag) rather than
    the size-optimal Newtype/Niche encoding, and its constructor tags are made
    GLOBALLY unique across all actors (see [Llvm_toplevel.build_ctor_info]).
    Both moves exist so that a message meant for actor B, delivered by mistake
    to actor A's mailbox, carries a tag A's dispatch does NOT handle — A's
    dispatch [ECase] then drops it via its default arm (parity with the
    interpreter's silent foreign-message drop) instead of MISROUTING its payload
    into A's first handler slot and reinterpreting it at the wrong type
    (memory-unsafe UB). Without the [Boxed] force, a single-handler actor's
    message is a Newtype (raw payload, NO tag), so a foreign message is
    indistinguishable at dispatch — there is nothing to check.

    NB: a user type literally named [Foo_Msg] would also be forced Boxed. That
    is a harmless (merely less size-optimal) classification, and the flat global
    type namespace already makes such a name an actor-message collision risk. *)
let is_actor_msg_name (tcon_name : string) : bool =
  let sfx = actor_msg_suffix in
  let nl = String.length tcon_name and sl = String.length sfx in
  nl > sl && String.sub tcon_name (nl - sl) sl = sfx

(** True if [fn_name] ends in the actor-dispatch-fn suffix ("..._dispatch"):
    ANY actor's dispatch fn, the stdlib's included.  Right for the runtime-call
    ABI ([Llvm_emit.clo_wrap_borrowed]: the message loop hands over no
    reference, whoever declared the actor).  WRONG for "does this actor have a
    hot-reload slot": use [Hot_reload.is_slot_actor_dispatch], which leaves the
    stdlib's actors off the boundary by loader provenance. *)
let is_actor_dispatch_fn (fn_name : string) : bool =
  let sfx = actor_dispatch_suffix in
  let nl = String.length fn_name and sl = String.length sfx in
  nl > sl && String.sub fn_name (nl - sl) sl = sfx

(** Suffix for an actor's `on_stop` callback fn ("Name" -> "Name_on_stop").
    Like dispatch, the runtime calls it through its [$clo_wrap] trampoline
    ([actor_green_thread] -> [actor_run_on_stop]) without handing over a
    reference to the actor record, so that trampoline must release nothing —
    see [Llvm_emit.clo_wrap_borrowed]. *)
let actor_on_stop_suffix = "_on_stop"

(** Suffix for an actor's generated state renderer ("Name" -> "Name_inspect",
    observe plan R4): lowered like `on_stop`, called by the runtime's actor
    loop through the same kind of trampoline, so it too must release nothing
    in [Llvm_emit.clo_wrap_borrowed]. *)
let actor_inspect_suffix = "_inspect"

let is_actor_inspect_fn (fn_name : string) : bool =
  let sfx = actor_inspect_suffix in
  let nl = String.length fn_name and sl = String.length sfx in
  nl > sl && String.sub fn_name (nl - sl) sl = sfx

(** Is [fn_name] an actor's `on_stop` callback fn? Suffix check, with the same
    looseness as [is_actor_dispatch_fn]: a user fn that happens to end in the
    suffix only loses its trampoline's release (a leak, never a crash). *)
let is_actor_on_stop_fn (fn_name : string) : bool =
  let sfx = actor_on_stop_suffix in
  let nl = String.length fn_name and sl = String.length sfx in
  nl > sl && String.sub fn_name (nl - sl) sl = sfx

(* ── State-migration fn naming convention (Phase5C-C.5) ─────────────────
   Hot-reload state migrations follow a `{actor_lower}_migrate_state`
   suffix convention (parent design: hcr-phase5-design.md; TIR/llvm_emit's
   `__migrate_<Actor>` alias export consumes it). Two DISTINCT predicates
   were independently name-sniffed at four sites before this consolidation
   — they are NOT the same check, so they stay separate here:
     - [is_migrate_fn_name]: bare "_migrate_state" suffix ("is this ANY
       migrate function?"), used by lib/tir/dce.ml (DCE seed), lib/tir/
       mono.ml (mono seed), and lib/tir/llvm_emit.ml (visibility-prefix
       decisions + the __migrate_<Actor> alias-export site).
     - [is_migrate_fn_for]: suffix + actor-prefix match ("is this the
       migrate fn for THIS actor?"), used by bin/main.ml's
       [find_migrate_fn] (the `--check-migration` SMT mode, which must
       disambiguate between multiple actors' migrate_state functions in
       the same program). *)

let migrate_state_suffix = "_migrate_state"

(** The message-migration pair (DD step 6, plan II.4.8): the user's
    `<actor>_migrate_msg` and the C-ABI wrapper desugar generates after it,
    `<actor>_migrate_msg__hcr`, which is exported as [@__migrate_msg_<Actor>]. *)
let migrate_msg_suffix = "_migrate_msg"
let migrate_msg_wrapper_suffix = "_migrate_msg__hcr"

(** The live-data check a `--hot-reload` build generates beside
    `<actor>_migrate_state` (Desugar_migrate_check): exported as
    [@__migrate_check_<Actor>], called by the reload server on a copy of
    every live state before ACTIVATE.  Its parameter is pinned owned
    (Borrow): the C caller hands it a reference. *)
let migrate_check_suffix = "_migrate_state__check"

let is_migrate_check_name (fn_name : string) : bool =
  let nl = String.length fn_name and sl = String.length migrate_check_suffix in
  nl >= sl && String.sub fn_name (nl - sl) sl = migrate_check_suffix

let has_suffix sfx (fn_name : string) =
  let nl = String.length fn_name and sl = String.length sfx in
  nl >= sl && String.sub fn_name (nl - sl) sl = sfx

(** True if [fn_name] is a hot-reload migration entry point: the
    "_migrate_state" suffix, or either half of the message-migration pair.
    All of them are DCE and mono roots and stay default-visible in a .so.
    Keep in step with [Typecheck_caps.is_migrate_fn_name]. *)
let is_migrate_fn_name (fn_name : string) : bool =
  has_suffix migrate_state_suffix fn_name
  || has_suffix migrate_msg_suffix fn_name
  || has_suffix migrate_msg_wrapper_suffix fn_name
  || has_suffix migrate_check_suffix fn_name

let is_migrate_msg_wrapper_name (fn_name : string) : bool =
  has_suffix migrate_msg_wrapper_suffix fn_name

(** True if [fn_name] is the migrate_state function for [actor]: it ends in
    "_migrate_state" AND the dotted-path component immediately before that
    suffix (i.e. everything after the last '.', or the whole prefix if
    there is no '.') equals [lowercase actor]. Mirrors bin/main.ml's
    [find_migrate_fn] `matches` helper exactly — used by the
    `--check-migration` SMT mode to pick out one actor's migration fn among
    possibly several in the same program. *)
let is_migrate_fn_for ~(actor : string) (fn_name : string) : bool =
  if not (has_suffix migrate_state_suffix fn_name) then false
  else begin
    let sfx = migrate_state_suffix in
    let n = String.length fn_name and suf_len = String.length sfx in
    let prefix = String.sub fn_name 0 (n - suf_len) in
    let last_part = match String.rindex_opt prefix '.' with
      | None   -> prefix
      | Some i -> String.sub prefix (i + 1) (String.length prefix - i - 1)
    in
    last_part = String.lowercase_ascii actor
  end

(* ── Bool tags: "True"/"False" / "true"/"false" / string_of_bool ────────
   Three distinct spellings coexist across the pipeline (documented, NOT
   unified this chunk — see the plan's Task 1 scope note: "ONLY centralize
   the producers; llvm_emit's capitalize-tolerant decoder stays as-is"):
     - lib/tir/lower.ml's if/then-else and assert desugaring-to-ECase
       synthesizes the CAPITALIZED branch tag "True" for the single
       explicit arm of a synthetic 2-branch bool case, leaving the
       else/panic arm as the ECase's wildcard [None] default (never an
       explicit "False" branch) — 3 sites (EIf, ECond, assert-lowering).
     - lib/tir/fusion.ml's generated fold/filter/map-fusion loop bodies
       synthesize a full two-ARM case with BOTH "True" AND "False" branch
       tags explicitly (no wildcard default) when dispatching on a
       predicate's result — 2 sites (gen_filter_fold, gen_map_filter_fold).
     - lib/tir/lower.ml's [pat_tag_and_subs] (PatLit(LitBool b)) instead
       produces the LOWERCASE [string_of_bool b] ("true"/"false") for an
       explicit `true`/`false` literal pattern written by the user — this
       is the one lower.ml site using [string_of_bool] instead of a
       literal "True" (the guard-desugaring site uses lowercase "true"
       explicitly, matching [string_of_bool]).
     - lib/tir/llvm_emit.ml's [is_bool_tag] / boolean-case dispatch
       tolerates BOTH capitalizations ("true" || "True" || "false" ||
       "False") when scanning branch tags — this decoder is explicitly
       OUT OF SCOPE for this chunk (plan: "stays as-is").
   This module centralizes the PRODUCER spellings so future producer
   sites reuse a name instead of re-typing "True"/"False" or
   [string_of_bool]; it does not change the decoder or attempt to unify
   the spellings. *)

(** The capitalized "true" branch tag synthesized for a 2-branch bool
    ECase. Used both where the other arm is a wildcard [None] default
    (lower.ml's if/else, assert) and where the other arm is an explicit
    "False" tag (fusion.ml's generated loops — see [synthetic_false_tag]).
    NOT used for literal `true`/`false` patterns — see [bool_lit_tag]. *)
let synthetic_true_tag = "True"

(* Emitted only on the equal-length arm of a native FP32 length guard. *)
let f32_map2_known_length = "__native_f32_arr_map2_inline_unboxed_known_length"

(** The capitalized "false" branch tag, used only where fusion.ml
    generates an explicit two-arm (True/False) ECase with no wildcard
    default. NOT used for literal `true`/`false` patterns — see
    [bool_lit_tag]. *)
let synthetic_false_tag = "False"

(** The branch tag for an explicit boolean literal pattern (`true` /
    `false` written by the user), lowercase. Mirrors [pat_tag_and_subs]'s
    [string_of_bool b] for [PatLit (LitBool b)]. *)
let bool_lit_tag (b : bool) : string = string_of_bool b

(* ── Test/setup synthetic fn names ──────────────────────────────────────
   Producer: lib/tir/lower_tests.ml mints "__march_test_KEY__" for each `test "..." do ... end` block, and the fixed names
   "__march_setup__" / "__march_setup_all__" for `setup`/`setup_all` blocks
   (last decl wins per lower.ml's comment).
   Consumers: lib/tir/dce.ml (keeps setup fns alive across DCE by exact
   name); lib/tir/llvm_emit.ml (locates the setup fns by exact name to wire
   test-harness entry points, 3 sites). *)

(** Synthetic fn name for a `test` block: a digest of the module it is in and
    its display name ([describe] labels included), and its number among the
    tests of the same module and name.  Not its position in the program: that
    would rename every later test when one is added, and `forge test
    --affected` compares a test with itself in the previous build. *)
let test_fn_name ~(mod_prefix : string) ~(display : string) ~(nth : int) : string =
  let d = String.sub (Digest.to_hex (Digest.string (mod_prefix ^ "\000" ^ display))) 0 16 in
  if nth = 0 then Printf.sprintf "__march_test_%s__" d
  else Printf.sprintf "__march_test_%s_%d__" d nth

(** Fixed synthetic fn name for a module's `setup` block. *)
let setup_fn_name = "__march_setup__"

(** Fixed synthetic fn name for a module's `setup_all` block. *)
let setup_all_fn_name = "__march_setup_all__"

(** The stdlib function every program entry calls first (ocap phase 4):
    [Authority.launch_init(request, scoped)], inserted by [Lower] at the
    front of [main] (or of a test binary's setup_all block). *)
let launch_init_fn = "Authority.launch_init"

(** The callee of the body of a stdlib fn that lazy lowering
    ([Lower.lower_module ~lazy_bodies]) never lowered because nothing the
    program reaches names it.  No builtin or function has this name, so a
    stub that survived to Mono or the emitter could not compile silently;
    [Dce_pre_mono.prune] refuses to reach one before that. *)
let unlowered_marker = "$march_unlowered"

(** Run-time frames for function `needs` clauses (ocap phase 4,
    [Auth_rt]).  A framed fn [f] keeps its name as the wrapper that enters
    the frame; its body moves to [f ^ auth_body_suffix], and the frame's
    layer is built by the zero-arg [f ^ auth_layer_suffix], whose every call
    the LLVM emitter routes through [march_cap_layer_once] (built once, then
    shared) and the JS emitter memoises.  The inliners leave the layer fn
    alone ([is_auth_layer_fn]) so that call survives to codegen. *)
let auth_body_suffix = "$auth"

(** The prefix [Auth_rt.captures] mints for the body of a self-recursive
    local fn it splits from its wrapper ([$authbody<k>_<host>]); [Mono]
    specializes the two together. *)
let auth_capture_body_prefix = "authbody"

let is_auth_capture_body (name : string) : bool =
  String.starts_with ~prefix:("$" ^ auth_capture_body_prefix) name
let auth_layer_suffix = "$auth_layer"
let enter_fn_name = "Authority.enter_fn"
let frame_in_force_name = "Authority.frame_in_force"
let frame_layer_fn_name = "Authority.frame_layer"

let is_auth_layer_fn (name : string) : bool =
  String.ends_with ~suffix:auth_layer_suffix name

(** A fn whose whole body is a kept literal [restrict] block keeps its name
    as the wrapper that enters the block's frame; the block's body moves to
    [f ^ restrict_body_suffix], where [f]'s own self calls are retargeted so
    they loop instead of re-entering a frame already in force
    ([Auth_rt.restricts]). *)
let restrict_body_suffix = "$restrict_body"

(** Dependency grants (ocap phase 6, [Auth_rt.grants]).  A fn of a granted
    package [p] keeps its name as the wrapper that enters the grant's frame;
    its body moves to [f ^ grant_body_suffix].  The package's layer is built
    by the zero-arg [grant_layer_fn_of p] (an [is_auth_layer_fn], so it is
    built once per call site like a function frame's) with
    [Authority.grant_layer] and entered with [Authority.enter_grant]. *)
let grant_body_suffix = "$grant"
let enter_grant_name = "Authority.enter_grant"
let grant_layer_builtin_name = "Authority.grant_layer"

(** Nested grants ([Auth_rt.edges]): a call (or value use) written in
    package A of package B's fn [f], under A's grant for B (edge [i]), goes
    through [edge_wrapper_name f i], which enters the edge's layer, built
    by the zero-arg [edge_layer_fn i] (an [is_auth_layer_fn]). *)
let edge_wrapper_name (f : string) (i : int) : string = f ^ "$edge" ^ string_of_int i
let edge_layer_fn (i : int) : string = "$edge" ^ string_of_int i ^ grant_body_suffix ^ auth_layer_suffix

(** Under grants, every call (and value use) of an [extern] [e] goes through
    [e ^ foreign_guard_suffix], which calls [foreign_guard_name] (refused by
    a grant layer that does not admit [IO.Foreign]) and then [e]
    ([Auth_rt.grants]). *)
let foreign_guard_suffix = "$foreign"
let foreign_guard_name = "Authority.foreign_guard"

(** [<p>$grant$auth_layer], [p] with every byte outside [A-Za-z0-9]
    (['_'] included) written [_xx], its hex code: a forge dep name may hold
    ['-'], which neither an LLVM nor a JS identifier takes, and the encoding
    must stay injective ([a-b] is [a_2db], [a_b] is [a_5fb]) or two
    packages would share one layer, one entering the other's grant. *)
let grant_layer_fn_of (pkg : string) : string =
  let b = Buffer.create (String.length pkg + 8) in
  String.iter
    (fun c ->
       match c with
       | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> Buffer.add_char b c
       | c -> Buffer.add_string b (Printf.sprintf "_%02x" (Char.code c)))
    pkg;
  Buffer.contents b ^ grant_body_suffix ^ auth_layer_suffix

(** The program entry among a module's fn names (in [tm_fns] order): a bare
    [main] if there is one, otherwise the last module-qualified [Mod.main].
    The one rule every backend applies (native, [--jit], JS) and that [Lower]
    uses to place the launch call; [March_ast.Cap_request.entry_main] is its
    AST twin, which the interpreter and the launch request use. *)
let entry_main_of_names (names : string list) : string option =
  if List.mem "main" names then Some "main"
  else
    List.fold_left
      (fun acc n ->
         if String.length n > 5 && String.ends_with ~suffix:".main" n then Some n else acc)
      None names

(* ── C-runtime extern prefix: "march_" ──────────────────────────────────
   Producer: lib/tir/lower.ml injects C-runtime extern calls (e.g.
   march_compare_int, march_hash_int) with this fixed prefix when
   synthesizing Ord$T.compare / Hash$T.hash wrapper bodies.
   Consumers: lib/tir/llvm_emit.ml checks this 6-char prefix at four
   aligned sites ([is_leaf_callee]'s reduction-check exemption, and three
   "is this AVar a first-class reference to a C-runtime extern, not a
   local/top-level fn" guards) — all four were byte-identical
   [String.length n >= 6 && String.sub n 0 6 = "march_"] checks before
   this move. (Historical note, B9: one of these briefly regressed to a
   7-char substring compared against the 6-char literal — permanently
   false — fixed 2026-07-01; all four sites now agree.) *)

(** Fixed prefix for compiler-internal C-runtime extern names. *)
let runtime_prefix = "march_"

(** True if [name] starts with the C-runtime extern prefix ("march_...").
    Mirrors the four byte-identical inline checks in llvm_emit.ml. *)
let has_runtime_prefix (name : string) : bool =
  let sfx = runtime_prefix in
  String.length name >= String.length sfx
  && String.sub name 0 (String.length sfx) = sfx

(* ── Synthesized deep-drop functions (lib/tir/drop.ml) ──────────────────── *)

(** Name prefix of the deep-drop functions synthesized by [Drop.run] —
    [__drop$<mangled type>].  A [$] guarantees no collision with a surface
    identifier (the lexer's [ident] rule admits no [$]). *)
let drop_fn_prefix = "__drop$"

(** The key [Drop] names a type's deep-drop function by
    ([drop_fn_prefix ^ drop_type_key ty]); moved here from [Drop.mangle] so
    [Dce] and the LLVM backend can name a record's drop function without
    depending on [Drop]. *)
let drop_type_key (ty : Tir.ty) : string =
  let seen : (string, int) Hashtbl.t = Hashtbl.create 4 in
  let var n =
    match Hashtbl.find_opt seen n with
    | Some k -> k
    | None -> let k = Hashtbl.length seen in Hashtbl.replace seen n k; k in
  let rec mangle (ty : Tir.ty) : string =
    match ty with
    | Tir.TInt -> "Int" | Tir.TFloat -> "Float" | Tir.TBool -> "Bool"
    | Tir.TString -> "String" | Tir.TUnit -> "Unit"
    | Tir.TTuple ts -> "T" ^ string_of_int (List.length ts)
                       ^ "_" ^ String.concat "_" (List.map mangle ts)
    | Tir.TRecord fs ->
      (* Field names AND types, sorted, not merely the arity.  This key is the
         memo key in [env.names] and the suffix of the synthesized function's
         name, so a bare "R<n>" made every n-field record collide: the first
         2-field record to be asked about decided the answer for all of them,
         and a memoized negative (no heap children) then suppressed the drop
         for a later { n : Int, s : String }, silently leaking its string.
         Names are part of the identity because the drop projects fields by
         name and TRecord's layout is name-sorted. *)
      let sorted = List.sort (fun (a, _) (b, _) -> String.compare a b) fs in
      "R" ^ string_of_int (List.length fs)
      ^ "_" ^ String.concat "_"
                (List.map (fun (n, t) -> n ^ "$" ^ mangle t) sorted)
    | Tir.TCon (n, []) -> String.map (fun c -> if c = '.' then '_' else c) n
    | Tir.TCon (n, args) ->
      String.map (fun c -> if c = '.' then '_' else c) n
      ^ "_" ^ String.concat "_" (List.map mangle args)
    | Tir.TFn _ -> "Fn"
    | Tir.TPtr _ -> "Ptr"
    (* Lowering's placeholder [TVar "_"] is not a residual variable: it is
       one fixed name, and [Kind] classifies it apart from the others
       ([borrowable_of]).  Spelled as before, so it never shares a key (and
       a memoized answer) with a real variable. *)
    | Tir.TVar "_" -> "V_"
    | Tir.TVar n -> "V" ^ string_of_int (var n)
  in
  mangle ty

(** The TIR type of an atom as the LLVM backend reads it
    ([Llvm_data.atom_tir_ty] is this function).  A record allocation's drop
    key is computed from these types in [Drop], [Dce] and [Llvm_data], so they
    must agree. *)
let atom_ty : Tir.atom -> Tir.ty = function
  | Tir.AVar v -> v.Tir.v_ty
  | Tir.ALit (March_ast.Ast.LitInt _)    -> Tir.TInt
  | Tir.ALit (March_ast.Ast.LitFloat _)  -> Tir.TFloat
  | Tir.ALit (March_ast.Ast.LitBool _)   -> Tir.TBool
  | Tir.ALit (March_ast.Ast.LitString _) -> Tir.TString
  | Tir.ALit (March_ast.Ast.LitAtom _)   -> Tir.TCon ("Atom", [])
  | Tir.ADefRef _ -> Tir.TVar "_"

(** The deep-drop function of a record allocated with [fields] (name, type),
    in any order: [Drop.run] synthesizes it for every record a function
    allocates that owns a heap field, [Dce] keeps it alive through the
    allocation, and the LLVM backend registers it with the runtime under the
    record's shape id, so a release of the record through an ERASED type
    ([march_decrc_erased]) is deep
    (specs/progress/2026-10-12-erased-record-shallow-release.md). *)
let record_drop_fn_name (fields : (string * Tir.ty) list) : string =
  let sorted = List.sort (fun (a, _) (b, _) -> String.compare a b) fields in
  drop_fn_prefix ^ drop_type_key (Tir.TRecord sorted)

(** Name prefix of the depth-taking variant [Drop] synthesizes beside
    [__drop$T] for a type whose drop can nest ([__dropd$T(x, depth)]; see
    [Drop.nest_ops]).  Deliberately NOT matched by [is_drop_fn]: only
    synthesized drop functions call it, and the passes that ask
    [is_drop_fn] look at cleanup ops in ordinary functions, which call
    [__drop$T]. *)
let drop_depth_fn_prefix = "__dropd$"

(** True if [name] is a synthesized deep-drop function.

    These calls REPLACE a bare [EDecRC] and are, like it, evaluated purely for
    effect and return [Unit].  Two consumers must therefore treat a call to one
    exactly as they treat the RC op it stands in for, or the substitution
    changes program meaning rather than just its RC bookkeeping:

    - [llvm_emit.ml]'s [ESeq] value rule ("e2 is an RC op → the seq's value is
      e1's").  Without this, [ESeq (walk(...), __drop$T(t))] takes the drop
      call's unit as its value and the function silently returns 0.
    - [llvm_tco.ml]'s [is_trivial_dec_chain]/[is_trivial_dec_chain_returning].
      Without this, a tail call followed by a drop is no longer a recognisable
      "call + cleanup chain", so the back-edge interception is lost and a
      self-tail-recursive traversal degrades to real stack recursion. *)
let is_drop_fn (name : string) : bool =
  let p = drop_fn_prefix in
  String.length name >= String.length p
  && String.sub name 0 (String.length p) = p

(** Name prefix of the in-place record updates [Drop] synthesizes:
    [__upd$<record>$$<field>$<field>(base, value, value)].  It takes over
    [base] and the values and answers the updated record: [base]'s own cell
    when that was its last reference, a copy otherwise. *)
let update_fn_prefix = "__upd$"

let is_update_fn (name : string) : bool =
  String.starts_with ~prefix:update_fn_prefix name

(** The [base] parameter of an update function.  Reserved so that the
    allocation contracts can tell the copy it makes of a SHARED base from an
    update written in the program: like the fresh cell of an [EReuse], the
    copy is the fallback, not the cost of the update. *)
let update_base_prefix = "$updbase"

(** Two operations the LLVM backend emits inline, and that only an update
    function contains: [is the count of this record 1?], and [store this value
    in the field of this name]. *)
let rc_unique_op = "__rc_is_unique"
let record_store_op = "__record_store"

(** The function a `~dl"..."` literal was moved to by the desugarer
    ([Desugar.dl_literal_call], which writes the same prefix): private, no
    parameters, its body `Datalog.of_string_exn` of a literal text.  Its
    result is a constant, so compiled code computes it once
    ([Llvm_toplevel.emit_fn], [march_module_let_value]):
    - [Inline.never_inline] keeps its calls calls;
    - [Drop.run] synthesizes the deep drop of its result type, which the
      runtime runs once, marking, to make the whole value immortal. *)
let once_fn_prefix = "$dl"

let is_once_fn (name : string) : bool =
  let short = match String.rindex_opt name '.' with
    | Some i -> String.sub name (i + 1) (String.length name - i - 1)
    | None -> name in
  let p = once_fn_prefix in
  let n = String.length short and k = String.length p in
  n > k && String.sub short 0 k = p
  && (let ok = ref true in
      String.iteri (fun i c -> if i >= k && not (c >= '0' && c <= '9') then ok := false) short;
      !ok)

(** Mono's rule for the impls an interface-method call [name] may dispatch
    to, over a dispatch table [tbl] ([Lower.get_iface_methods ()]): the name
    as written, else (with [to_string_alias], the default) the universal
    formatter [to_string] read as the Show interface's [show], else the same
    lookup with its first module qualifier stripped ([Conduit.Storage.get]
    -> [Storage.get] -> [get]).  The one copy [Mono] resolves with and
    [Auth_rt.grants] seeds its dispatch reach with, so the two cannot drift. *)
let rec find_iface_impls ?(to_string_alias = true) (tbl : (string, 'a) Hashtbl.t) (name : string)
  : 'a option =
  match Hashtbl.find_opt tbl name with
  | Some impls -> Some impls
  | None -> (
    match String.index_opt name '.' with
    | None -> if to_string_alias && name = "to_string" then Hashtbl.find_opt tbl "show" else None
    | Some i ->
      find_iface_impls ~to_string_alias tbl (String.sub name (i + 1) (String.length name - i - 1)))
