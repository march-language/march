(** March tree-walking interpreter.

    Evaluates a desugared [Ast.module_] directly, without any prior type
    information.  Useful for quick prototyping, REPL experimentation, and as
    a reference semantics for the compiler back-end.

    Design notes:
    - Values are OCaml heap objects; no explicit memory management.
    - Environments are association lists; later entries shadow earlier ones.
    - Two-pass module evaluation: pass 1 installs mutable stubs so that
      mutually-recursive top-level functions can reference each other; pass 2
      fills the stubs with real closures.
    - Pattern matching raises [Match_failure] when no branch matches. *)

(* Sections (grep for "§N" to jump):
     §1  Actor runtime
     §2  Tap bus — thread-safe value inspector (Clojure tap> model)
     §3  Exceptions
     §4  Built-in environment
     §5  Phase 1: Monitors, Links, and crash_actor (must precede base_env)
     §6  FFI extern stub table
     §7  FFI Marshal Layer — see specs/plans/2026-06-22-ffi-interpreter-full.md
     §8  Evaluation
     §9  Phase 2/3: Initialize eval_expr_hook for supervisor restarts
     §10  Task builtins
     §11  App / Supervisor machinery
     §12  App / Supervisor machinery
     §13  Module evaluation
     §14  Test runner
     §15  Doctest runner

   The builtin table, the protocol runtimes, the shared runtime state and
   the value/env types live in sibling modules — see eval_builtins.ml,
   eval_net.ml, eval_session.ml, eval_simd.ml, eval_runtime.ml,
   eval_prim.ml and eval_types.ml. *)

open March_ast.Ast

(* Value and environment types moved to eval_types.ml.  Re-exported so
   [Eval.value] / [Eval.env] keep working for existing call sites. *)
include Eval_types

(* Simd 128-bit vector ops and the NativeArray narrow-width (f32/i32/u8)
   helpers moved to eval_simd.ml.  [include] (not [open]) because [base_env]
   calls them unqualified *and* the test suite reaches them through
   [let open March_eval.Eval in ... f32_round]. *)
include Eval_simd

(* Shared runtime state and value rendering ([value_to_string], the vault
   registry) moved to eval_runtime.ml — eval_net.ml needs them and eval.ml
   depends on eval_net.ml, so they may no longer live here. *)
include Eval_runtime

(* Session-typed channel + MPST runtimes moved to eval_session.ml.
   [include] so [base_env] keeps calling [chan_new] / [mpst_send] / … by
   their bare names. *)
include Eval_session

(* CSV reader, HTTP server, WebSocket framing and the non-blocking connection
   multiplexer moved to eval_net.ml.  [include] so [base_env] and the rest of
   eval.ml keep calling [tcp_send_all] / [csv_open_impl] / … by bare name. *)
include Eval_net

(* =================================================================
   §1  Actor runtime
   ================================================================= *)













(** Allocates negative virtual pids to avoid collisions with real actor pids. *)
(* `$dl<digits>`, possibly module-qualified: see [Desugar.dl_once_prefix]. *)
let is_dl_once_name (name : string) : bool =
  let short = match String.rindex_opt name '.' with
    | Some i -> String.sub name (i + 1) (String.length name - i - 1)
    | None -> name in
  let n = String.length short in
  n > 3 && String.sub short 0 3 = "$dl"
  && (let ok = ref true in
      String.iteri (fun i c -> if i >= 3 && not (c >= '0' && c <= '9') then ok := false) short;
      !ok)

(* The function a `~dl"..."` literal was moved to is a constant: [call]
   computed at its first use and kept, as compiled code keeps it
   ([Llvm_toplevel.once_fn]).  Any other function: [call] unchanged. *)
let dl_once (def : March_ast.Ast.fn_def) (arity : int) (call : 'a -> 'b) : 'a -> 'b =
  if arity = 0 && is_dl_once_name def.March_ast.Ast.fn_name.txt then begin
    let memo = ref None in
    fun args ->
      match !memo with
      | Some v -> v
      | None -> let v = call args in memo := Some v; v
  end else call

let dyn_sup_next_vpid  : int ref = ref (-1)

(** Task registry — maps task IDs to their result. *)
type task_entry = {
  te_id               : int;
  mutable te_result   : value option;
  te_thunk            : value;    (** The closure to execute *)
  mutable te_cancelled: bool;     (** True if the task was cancelled before await *)
  mutable te_observed : bool;
  (** True once an await or poll has answered the task's result.  The task ran
      at spawn, but until then the program cannot tell that from a task still
      running, so a cancel completes it as cancelled (as compiled code does
      for a cancel before or during the run).  After, the program has seen it
      complete, and a cancel does nothing, as compiled.
      specs/progress/2026-12-15-compiled-task-cancel-by-id-races-task-start.md *)
}

let task_registry : (int, task_entry) Hashtbl.t = Hashtbl.create 16
let next_task_id : int ref = ref 0






(** Doc registry: fully-qualified name → doc string.
    Populated when [eval_decl] encounters a [DFn] with [fn_doc = Some s]. *)
let doc_registry : (string, string) Hashtbl.t = Hashtbl.create 32


(** General-interface method dispatch table — maps (iface_name, method_name,
    type_name) to the concrete method value, so a call to a general (non
    type-dispatched-builtin) interface method routes by the FIRST argument's
    runtime type instead of the last-bound name. Keyed by method too (unlike
    [impl_tbl]'s single (iface,type) slot) so a MULTI-method interface's methods
    don't overwrite each other. [type_name] is the declaring-module-qualified
    identity for a colliding short name, else the bare name (see DImpl eval). *)
let iface_method_tbl : (string * string * string, value) Hashtbl.t = Hashtbl.create 8

(** Interface methods that are dispatched by the argument's type through a
    type-directed builtin ([show], [eq], [compare], [hash], [to_json]) rather
    than by name.

    For these, the DImpl eval must NOT bind the bare method name in the outer
    env: doing so lets the last-registered impl shadow the builtin, so a second
    `derive` of the same interface breaks dispatch for the first type (wrong
    result, or a non-exhaustive-match panic when the wrong impl's clauses run).
    Instead they are registered only in [impl_tbl], keyed by (iface, type), and
    the builtin resolves the correct impl from the value's type at call time.
    A plain (non-self-referential) closure is used so recursive calls in the
    body (e.g. [eq] on nested fields) also route through builtin dispatch.

    [("JsonTo", "to_json")] is included for the same reason: without it, the
    DImpl eval's catch-all branch (`eval_decl env (DFn (fn_def, sp))`) binds
    `to_json` into a SELF-recursive closure (via [eval_decl]'s DFn case),
    so a bare `to_json(...)` call inside one type's derived encoder body —
    emitted by `encoder_for_ty`'s recursive-call fallback for any non-scalar
    field, e.g. a field whose type is another `derive Json` record — calls
    right back into the ENCLOSING type's own encoder instead of dispatching
    by the field VALUE's runtime type. Concretely: `type Inner = { id: Int }`
    nested inside `type Outer = { label: String, inner: Inner }`, both
    `derive Json`, made `to_json(outer_val)` panic with "record has no field
    'label'" — it silently re-entered `Outer`'s own encoder on the `Inner`
    value. `to_json` itself is never bound in the env either way (see the
    [is_json_iface] branch below), so marking it type-dispatched only changes
    which KIND of closure the DImpl eval builds for the impl_tbl entry — from
    self-referential to plain — with no other observable effect. [from_json]
    is deliberately NOT included: unlike `to_json`, there is no value of the
    target type in hand at a `from_json` call site to dispatch on (its
    dispatch is by JSON shape, at the return type, not the argument type) —
    see `specs/2026-07-31-json-from-json-dispatch-design.md`. *)
let is_type_dispatched_method iface meth =
  match iface, meth with
  | "Show", "show" | "Eq", "eq" | "Ord", "compare" | "Hash", "hash"
  | "JsonTo", "to_json" -> true
  | _ -> false

let is_json_iface_name (iface : string) : bool = String.starts_with ~prefix:"Json" iface

(** Whether [iface] is a built-in interface whose value-level dispatch reads
    [impl_tbl] under the shared (iface, type) key (see [is_type_dispatched_method]).

    Such an interface has exactly ONE dispatch method (Eq→eq, Ord→compare,
    Show→show, Hash→hash), but a user may declare it with the built-in name and
    give it EXTRA methods — e.g. [Eq]'s default [neq], or [Ord]'s [lt]/[gt]/
    [le]/[ge].  Those extra methods must NOT be written into [impl_tbl], or they
    clobber the dispatch method under the same key: the builtin then invokes the
    wrong method and [neq → eq → neq] recurses forever (stack overflow).
    Interfaces excluded here (Json, Drop, user interfaces) have no EXTRA
    method that could collide with a single dispatch slot the way [Eq]'s
    [neq] or [Ord]'s [lt]/[gt] can, so they don't need this exclusivity
    protection — [JsonTo]'s `to_json` is still a genuine
    [is_type_dispatched_method] and still reads/writes its (iface, type)
    [impl_tbl] entry by value (see the `to_json` builtin above); it just
    doesn't need to be excluded from anything here. *)
let is_type_dispatched_iface = function
  | "Show" | "Eq" | "Ord" | "Hash" -> true
  | _ -> false


(** The functions each module being evaluated declares itself, innermost
    module first.  A bulk import (`use M.*`, `use M` except ...) never rebinds
    one of them, wherever the `use` sits: a module's own definition shadows a
    bulk import, the rule the typechecker applies ([env.local_fns]) and that
    lowering follows.  The interpreter used to let a `use` placed after the
    definition win (specs/progress/2026-10-30-interpreter-compiler-name-resolution-diverge.md). *)
let local_def_scopes : string list list ref = ref []

let local_fn_names (decls : decl list) : string list =
  List.filter_map (function DFn (d, _) -> Some d.fn_name.txt | _ -> None) decls

let defined_locally (short : string) : bool =
  match !local_def_scopes with
  | names :: _ -> List.mem short names
  | [] -> false

(** Members a glob import does not bring in, as the typechecker decides it
    ([import_blocked], and a private member is never exported): bare name ->
    the module path it is declared under, its value, and, for an
    `@[stdlib_internal]` one, where it is declared.  A module's private fns are in its
    exported bindings too, since desugar qualifies a sibling call, so
    `use A.*` followed by `use B.*` bound [B]'s private [f] over [A]'s public
    one.  Compared by value as well as by path: two modules may share a path
    relative to where the `use` stands.
    specs/progress/2026-12-21-later-glob-import-first-wins-compiled.md *)
let unimportable : (string, string * value * [ `Private | `Internal of span ]) Hashtbl.t =
  Hashtbl.create 64

(** Whether an import written at [at] may not name an `@[stdlib_internal]` fn
    declared at [def].  Installed by the driver from the typechecker's rule,
    which this library cannot name. *)
let internal_import_blocked : (def:span -> at:span -> bool) ref =
  ref (fun ~def:_ ~at:_ -> false)

(** [note_unimportable path decls env]: record the ones [decls], the module at
    [path] (with its trailing dot), declares. *)
let note_unimportable (path : string) (decls : decl list) env : unit =
  let note (n : name) why =
    match List.assoc_opt n.txt env with
    | Some v ->
      let q = path ^ n.txt in
      (* A module evaluated again (the REPL) replaces its entry. *)
      let others = List.filter (fun (q', _, _) -> q' <> q) (Hashtbl.find_all unimportable n.txt) in
      while Hashtbl.mem unimportable n.txt do Hashtbl.remove unimportable n.txt done;
      List.iter (Hashtbl.add unimportable n.txt) ((q, v, why) :: others)
    | None -> ()
  in
  List.iter (function
      | DFn (d, _) when d.fn_vis = Private -> note d.fn_name `Private
      | DFn (d, _) when List.mem "stdlib_internal" d.fn_attrs ->
        note d.fn_name (`Internal d.fn_name.span)
      | DLet (Private, { bind_pat = PatVar n; _ }, _) -> note n `Private
      | _ -> ()) decls

(** Whether a bulk import written at [sp] brings in [v], bound as [key]. *)
let importable (sp : span) (key : string) (v : value) : bool =
  let base = match String.rindex_opt key '.' with
    | Some i -> String.sub key (i + 1) (String.length key - i - 1)
    | None -> key in
  not (List.exists (fun (q, v', why) ->
      v' == v
      && (String.equal q key || String.ends_with ~suffix:("." ^ key) q)
      && (match why with
          | `Private -> true
          | `Internal def -> !internal_import_blocked ~def ~at:sp))
      (Hashtbl.find_all unimportable base))

(** Same-short-name type collision set — the interpreter's counterpart to
    [Collision_set] in lib/tir (native/TIR backend, Task 0 of
    specs/plans/2026-07-20-fqn-impl-dispatch-identity.md). The interpreter
    never lowers to TIR, so this walks the AST directly instead of
    [Tir.type_def]s. Maps a type's bare declared short name -> present iff
    2+ DISTINCT declaring-module-qualified names (e.g. "NA.Thing" and
    "NB.Thing") declare it somewhere in the module being run. A short name
    declared exactly once — by far the common case — must be ABSENT (not
    present with degenerate content): every consumer's gate is "member of
    this table", so the non-colliding path must stay cheap and exact.
    Computed once per [eval_module_env] run, from the FULL AST upfront
    (before any [DType]/[DImpl] is evaluated) since eval order alone can't
    tell a first same-short-name declaration from the only one. *)
let type_collision_set : (string, unit) Hashtbl.t = Hashtbl.create 16

(** [impl_tbl] bare (iface, type) slots written by an impl whose type is NOT
    module-qualified for dispatch (see the DImpl arm): a colliding nested
    type's impl leaves them alone. *)
let bare_slot_exact : (string * string, unit) Hashtbl.t = Hashtbl.create 16

let is_colliding_type_name (short_name : string) : bool =
  Hashtbl.mem type_collision_set short_name

(** The interpreter's builtin ADTs: no [DType] declares them (their ctors are
    pre-registered in [ctor_type_tbl]), and the prelude's `impl Show(Option(a))`
    and siblings sit at the top level, keyed by the bare name. *)
let builtin_adt_names = [ "Option"; "Result"; "List" ]

(** short name -> the source file of the entry module's own TOP-LEVEL variant
    of that builtin-ADT name (`type Option = Has(Int) | Empty` in `mod Main`).
    The entry module and the prelude are both unwrapped to the top level, so
    the module prefix cannot tell the user's type (or its impls) from the
    builtin's: the declaration's file does.  Filled by
    [compute_type_collision_set]. *)
let entry_builtin_shadow : (string, string) Hashtbl.t = Hashtbl.create 4

(** The entry module's name, for [entry_shadow_identity]. *)
let entry_module_name : string ref = ref ""

(** The dispatch identity of the type [short] declared, or implemented, by a
    top-level declaration whose span is in [file]: [Main.Option] when it is
    the entry module's own variant named like a builtin ADT, so its
    constructors and its Show/Eq/... impls get dispatch slots of their own
    instead of taking over the builtin's (the typechecker's identity for the
    same type, [Typecheck_nominal]).  [None] for anything else, nested
    declarations included: their module prefix already qualifies them. *)
let entry_shadow_identity (short : string) (file : string) : string option =
  match Hashtbl.find_opt entry_builtin_shadow short with
  | Some f when f = file && !entry_module_name <> "" ->
    Some (!entry_module_name ^ "." ^ short)
  | _ -> None

(** (module-prefix, bare ctor name) -> declaring type's SHORT name, populated
    ONLY for a ctor that is BOTH (a) declared PUBLIC by a colliding type (see
    [type_collision_set]) AND (b) shared by name with another PUBLIC
    candidate in that SAME collision group — e.g. "Shared" declared `type`
    (public) by both DcA.Thing and DcB.Thing. Mirrors typecheck.ml's Task-1
    [ctor_names_of]/[ctor_sets_disjoint] double-collision check, at the AST
    level instead of [env.ctors]. A ctor unique to exactly one candidate
    (e.g. "OnlyA", only ever declared by DcA.Thing) is deliberately ABSENT:
    its bare tag alone already disambiguates at the value level, so
    [ECon]/[match_pattern] should leave it bare exactly as before this table
    existed. Keyed by MODULE prefix (not type name) because that's all a
    bare [ECon]/[PatCon] site has at eval time — see
    [effective_module_prefix]; the corresponding type name is looked up here
    so the qualified tag can still embed it (e.g. "DcA.Thing.Shared"),
    matching [register_type_ctors]'s own qualified-tag registration.

    PRIVATE (`ptype`) candidates are EXCLUDED from this table entirely —
    not just from counting towards "shared", but never registered as a
    qualification source even if their own ctor happens to coincide with a
    PUBLIC candidate elsewhere. Found empirically (regression on the full
    suite): stdlib/seq.march and stdlib/file.march each independently
    declare `ptype Seq(a) = Seq(a)` — same short name, same sole ctor name,
    a textbook "double collision" by this table's naive definition — but
    this is a DELIBERATE structural-interop pattern (file.march's own
    comment: redeclaring the shape "avoids dependency" on seq.march), and
    (History: file.march no longer declares its own Seq, it builds a
    `Seq.Seq`; the ptype rule below still covers the same pattern in user
    code.) `File.with_lines`'s callback constructed a `File.Seq` value that the
    CALLER then feeds through `Seq.map`/`Seq.to_list` (a DIFFERENT
    module's functions) on purpose — qualifying either side's tag broke
    this cross-module hand-off (`Seq.map`'s own `Seq(...)` pattern no
    longer matched a `File`-qualified tag). A `ptype` is module-internal by
    construction (never nominally identified from outside its own module —
    only used, as here, via ITS SHAPE), so treating two independent
    `ptype` redeclarations as a genuinely ambiguous double-collision is the
    wrong call: only PUBLIC same-short-name types (the plan's actual target
    — two types each `impl`-ing the same interface) get qualified.

    A SECOND filter, found via the SAME full-suite regression sweep: a
    short name must ALSO have at least one `impl` block somewhere in the
    program (any interface, any candidate) to participate — see
    [compute_type_collision_set]'s [types_with_any_impl]. `bin/main.exe`
    (the real compiler entry, used by [test_codegen.ml]'s
    interp/compiled-parity tests) auto-loads a broad stdlib prelude
    regardless of what the user's own program needs, so a user type's bare
    short name routinely coincides with an UNRELATED stdlib type's name by
    pure accident — e.g. an MPST test's own marker `type Server = Server`
    (a multiparty-session-types ROLE token, zero impls, never dispatched
    through any interface) collided with `stdlib/http_server.march`'s
    unrelated, also-public `type Server = Server(...)` purely by name.
    MPST's own runtime resolves role names by reading a [VCon]'s tag as a
    raw string key ("has no channel to `Server`") — qualifying it broke
    that lookup, even though NOTHING about MPST roles is genuinely
    coherence-ambiguous (no interface, no dispatch). Requiring an `impl`
    scopes qualification to the plan's actual target — two same-short-name
    types that are BOTH the subject of at least one `impl` block, the
    shape that creates observable dispatch ambiguity in the first place —
    while excluding plain marker/sentinel types that merely happen to
    share a common name with something elsewhere in the (often much
    larger, auto-loaded) combined program. *)
let colliding_ctor_type_by_module : (string * string, string) Hashtbl.t =
  Hashtbl.create 16

(** [Some short_type_name] iff [ctor_name] referenced bare from module
    [module_prefix] needs collision qualification — see
    [colliding_ctor_type_by_module]. *)
let colliding_shared_ctor_type (module_prefix : string) (ctor_name : string)
  : string option =
  Hashtbl.find_opt colliding_ctor_type_by_module (module_prefix, ctor_name)

(* ── Actor message identity ───────────────────────────────────────────────
   A [VCon] carries only its tag, so dispatch by handler NAME let a variant
   `Tok.Inc(-1)`, or another same-state actor's `Inc`, run this actor's `Inc`
   handler, which compiled code (globally unique message tags) drops.  When
   the driver hands in the typechecker's types ([ctor_type_of_span]), a
   construction of an actor message whose name some handler uses is tagged
   `<Actor>_Msg.<Msg>` ([msg_tag_of_con]); dispatch runs such a tag only on
   its own actor and, for a name another actor or a variant shares, drops a
   bare tag the interpreter did not build itself ([handler_for_msg]).
   Patterns and printing see the bare name ([strip_msg_qual]).  Without
   types (the REPL, tests that skip the typechecker) tags stay bare and
   dispatch is by name, as before.  Todo
   specs/progress/2026-11-04-interp-actor-dispatch-by-name.md. *)

(** The constructor's checked type name at a span, set by the driver. *)
let ctor_type_of_span : (span -> string option) ref = ref (fun _ -> None)

(** True once the driver has set [ctor_type_of_span]. *)
let typed_messages : bool ref = ref false

(** handler name -> the actors (decl names) that define it. *)
let handler_actors : (string, string list) Hashtbl.t = Hashtbl.create 16

(** Every variant constructor name declared anywhere. *)
let variant_ctor_names : (string, unit) Hashtbl.t = Hashtbl.create 64

(** The `<Actor>_Msg` prefixes [msg_tag_of_con] has put on a tag. *)
let msg_qualified_types : (string, unit) Hashtbl.t = Hashtbl.create 8

let actor_msg_suffix = "_Msg"

let last_segment (s : string) : string =
  match String.rindex_opt s '.' with
  | Some i -> String.sub s (i + 1) (String.length s - i - 1)
  | None -> s

(** The actor whose message type is [tn] (`Counter_Msg`, possibly
    module-qualified), when [tn] names one. *)
let actor_of_msg_type (tn : string) : string option =
  let t = last_segment tn in
  let n = String.length t and k = String.length actor_msg_suffix in
  if n > k && String.sub t (n - k) k = actor_msg_suffix then
    let a = String.sub t 0 (n - k) in
    if Hashtbl.fold (fun _ owners acc -> acc || List.mem a owners) handler_actors false
    then Some a else None
  else None

let note_actor_handlers (actor : string) (handlers : actor_handler list) : unit =
  List.iter (fun (h : actor_handler) ->
      let owners = Option.value ~default:[] (Hashtbl.find_opt handler_actors h.ah_msg.txt) in
      if not (List.mem actor owners) then
        Hashtbl.replace handler_actors h.ah_msg.txt (actor :: owners))
    handlers

(** A message name that two actors' handlers, or a handler and a variant,
    share. *)
let shared_msg_name (n : string) : bool =
  match Hashtbl.find_opt handler_actors n with
  | Some (_ :: _ :: _) -> true
  | Some [ _ ] -> Hashtbl.mem variant_ctor_names n
  | _ -> false

(** The tag for constructor [bare] built at [sp], when it is an actor
    message whose name a handler uses. *)
let msg_tag_of_con (bare : string) (sp : span) : string option =
  if not (Hashtbl.mem handler_actors bare) then None
  else match !ctor_type_of_span sp with
    | Some tn when actor_of_msg_type tn <> None ->
      let tn = last_segment tn in
      Hashtbl.replace msg_qualified_types tn ();
      Some (tn ^ "." ^ bare)
    | _ -> None

(** The handler name of an [actor_call] request ([runtime_call_prefix]). *)
let runtime_call_handler (tag : string) : string option =
  let k = String.length runtime_call_prefix in
  if String.length tag > k && String.sub tag 0 k = runtime_call_prefix
  then Some (String.sub tag k (String.length tag - k)) else None

(** [tag] without a `<Actor>_Msg.` prefix [msg_tag_of_con] put there, or the
    [runtime_call_prefix] [actor_call] put there. *)
let strip_msg_qual (tag : string) : string =
  match runtime_call_handler tag with Some h -> h | None ->
  match String.rindex_opt tag '.' with
  | Some i when Hashtbl.mem msg_qualified_types (String.sub tag 0 i) ->
    String.sub tag (i + 1) (String.length tag - i - 1)
  | _ -> tag

(** Messages the interpreter itself enqueues, always bare. *)
let runtime_built_msg (tag : string) : bool =
  tag = "Shutdown" || tag = "Down" || tag = "$sys_inspect"

(** The handler of actor [actor_name] (its spawn name) that runs message
    [tag]: a `<A>_Msg.<M>` tag only on actor [A]; a bare tag by name, unless
    the name is shared and the interpreter did not build the message. *)
let handler_for_msg (actor_name : string) (handlers : actor_handler list) (tag : string)
  : actor_handler option =
  let find n = List.find_opt (fun (h : actor_handler) -> h.ah_msg.txt = n) handlers in
  match runtime_call_handler tag with Some h -> find h | None ->
  match String.rindex_opt tag '.' with
  | Some i when Hashtbl.mem msg_qualified_types (String.sub tag 0 i) ->
    let tn = String.sub tag 0 i in
    let m = String.sub tag (i + 1) (String.length tag - i - 1) in
    if actor_of_msg_type tn = Some (last_segment actor_name) then find m else None
  | _ ->
    if !typed_messages && shared_msg_name tag && not (runtime_built_msg tag) then None
    else find tag

(** Populate [type_collision_set] AND [colliding_ctor_type_by_module] by
    walking [decls] recursively (descending into [DMod], accumulating a
    "Sub.Sub2." prefix the same way [module_stack]/[current_doc_prefix] do
    at eval time — see the [DMod] arm of [eval_decl] below), collecting
    every [DType]/[DAlwaysLinearType]'s declaring-module-qualified name,
    visibility, AND (for [TDVariant]s) its constructor names.
    [type_collision_set] itself is computed from EVERY candidate regardless
    of visibility — unchanged from the parent FQN plan's own Task 5, whose
    existing consumers ([ctor_qualified_type_tbl]/[dispatch_type_name_of_value],
    general-interface dispatch) already rely on that broader membership and
    are NOT touched by this task. Only [colliding_ctor_type_by_module] (this
    task's new, more invasive, VCon-tag-identity-affecting table) applies
    the additional public-only filter — see its own doc comment. *)
let compute_type_collision_set (decls : decl list) : unit =
  Hashtbl.reset type_collision_set;
  Hashtbl.reset colliding_ctor_type_by_module;
  Hashtbl.reset entry_builtin_shadow;
  List.iter (function
      | DType (_, name, _, TDVariant _, sp) | DAlwaysLinearType (_, _, name, _, TDVariant _, sp)
        when List.mem name.txt builtin_adt_names ->
        Hashtbl.replace entry_builtin_shadow name.txt sp.file
      | _ -> ()) decls;
  (* short type name -> (module_prefix, qualified_name, visibility, ctor_names)
     list, one entry per distinct qualified declaration seen. *)
  let by_short : (string, (string * string * visibility * string list) list) Hashtbl.t =
    Hashtbl.create 16 in
  (* Short type names with at least one `impl` block anywhere in the
     program (any interface, any candidate) — see [colliding_ctor_type_by_module]'s
     doc comment for why this second filter exists. *)
  let types_with_any_impl : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  (* The compiler's own always-injected prelude ADTs (Option/Result/List —
     see the native mirror [Lower.builtin_type_defs]) are seeded as a
     bare-prefix ("") PUBLIC candidate up front, and unconditionally marked
     impl-bearing. Unlike the Seq/Server false positives the impl-presence
     filter above exists to exclude (a deliberate same-shape structural
     handoff, or a raw-string-key marker type), a user type reusing one of
     these three exact bare names is NEVER a legitimate alias of the
     interpreter's own builtin ctor table (registered separately, never as
     a [DType] AST node, so it was otherwise invisible to this walk) — it is
     always a genuine nominal collision that must be qualified. Without this
     seed, a no-`impl` user `type Result = Ok(...) | Err(...)` collided with
     the builtin Result/Ok/Err with no qualification ever applied on either
     backend (P0: builtin-ctor-collision-gap, 2026-07-22). *)
  List.iter (fun (name, ctors) ->
      Hashtbl.replace by_short name [("", name, Public, ctors)];
      Hashtbl.replace types_with_any_impl name ()
    ) ["Option", ["None"; "Some"]; "Result", ["Ok"; "Err"]; "List", ["Nil"; "Cons"]];
  let add_qualified prefix qualified vis ctor_names =
    let short = match String.rindex_opt qualified '.' with
      | None   -> qualified
      | Some i -> String.sub qualified (i + 1) (String.length qualified - i - 1)
    in
    let existing = match Hashtbl.find_opt by_short short with Some l -> l | None -> [] in
    if not (List.exists (fun (_, q, _, _) -> q = qualified) existing) then
      Hashtbl.replace by_short short ((prefix, qualified, vis, ctor_names) :: existing)
  in
  let rec walk prefix ds =
    List.iter (function
        | DType (vis, name, _, type_def, _) | DAlwaysLinearType (_, vis, name, _, type_def, _) ->
          let ctor_names = match type_def with
            | TDVariant variants -> List.map (fun (v : variant) -> v.var_name.txt) variants
            | _ -> []
          in
          add_qualified prefix (prefix ^ name.txt) vis ctor_names
        | DImpl (idef, _) ->
          let impl_short = match idef.impl_ty with
            | TyCon (n, _) -> n.txt
            | TyVar n      -> n.txt
            | _            -> ""
          in
          if impl_short <> "" then Hashtbl.replace types_with_any_impl impl_short ()
        | DMod (sub, _, inner, _) -> walk (prefix ^ sub.txt ^ ".") inner
        | _ -> ()
      ) ds
  in
  walk "" decls;
  Hashtbl.iter (fun short candidates ->
      if List.length candidates >= 2 then begin
        Hashtbl.replace type_collision_set short ();
        (* Only PUBLIC candidates of a short name that ALSO has at least one
           `impl` block anywhere participate in shared-ctor qualification
           (see [colliding_ctor_type_by_module]'s doc comment for why —
           excludes both the stdlib's own `ptype Seq(a) = Seq(a)` duplicate
           in seq.march/file.march, and impl-less marker types like MPST's
           `type Server = Server` colliding by pure accident with
           stdlib/http_server.march's unrelated `Server`). *)
        let public_candidates =
          if not (Hashtbl.mem types_with_any_impl short) then []
          else List.filter (fun (_, _, vis, _) -> vis = Public) candidates
        in
        (* How many DISTINCT public candidates in this group declare each
           ctor name (dedup within one candidate's own list first, so a
           type that somehow lists a ctor twice doesn't inflate its own
           count). *)
        let ctor_counts : (string, int) Hashtbl.t = Hashtbl.create 8 in
        List.iter (fun (_, _, _, ctors) ->
            List.iter (fun c ->
                let n = match Hashtbl.find_opt ctor_counts c with Some n -> n | None -> 0 in
                Hashtbl.replace ctor_counts c (n + 1)
              ) (List.sort_uniq String.compare ctors)
          ) public_candidates;
        List.iter (fun (prefix, _, _, ctors) ->
            List.iter (fun c ->
                match Hashtbl.find_opt ctor_counts c with
                | Some n when n >= 2 ->
                  Hashtbl.replace colliding_ctor_type_by_module (prefix, c) short
                | _ -> ()
              ) ctors
          ) public_candidates
      end
    ) by_short



(** Names of `resource`-declared FFI types (e.g. `resource Db`), populated
    alongside [ffi_type_decl_tbl] when [eval_decl] processes [DType] nodes.

    The parser desugars `resource Foo` to [DType (Public, "Foo", [], TDVariant [], _)]
    (see lib/parser/parser.mly, resource_decl) — an empty-constructor variant.
    Every *other* grammar production for a type declaration requires
    [separated_nonempty_list(PIPE, variant)], i.e. at least one constructor,
    so [TDVariant []] is a structurally reliable signal that a [DType] came
    from a `resource` declaration and not a genuine user type. We use that
    signal here (rather than adding a new AST decl constructor, which would
    force exhaustiveness updates across ~90 unrelated match sites in
    typecheck/lower/borrow/format for no behavioral gain) to mark the name as
    opaque: the FFI marshal layer must treat it as a raw handle ([VResource])
    instead of trying to interpret it as a zero-case variant discriminant. *)
let ffi_resource_tbl : (string, unit) Hashtbl.t = Hashtbl.create 16


(** Global module member registry — maps "ModName.member" to its value.
    Populated as [DMod] nodes are evaluated.  Used by [EField] qualified
    lookup so that cross-module references work regardless of load order:
    a closure captured in Router can call UsersController.index even if
    UsersController hadn't been evaluated yet when Router was defined,
    because the lookup happens at *call time* against this registry.
    Reset at the start of each [eval_module_env] run. *)
let module_registry : (string, value) Hashtbl.t = Hashtbl.create 64

(** The qualified name of the program's entry `main` ([main], [App.main]):
    [March_ast.Cap_request.entry_main] of the module being run, set by
    [eval_module_env].  [None] outside a program run (the REPL, a unit test
    evaluating declarations one by one), where the entry is a bare [main]. *)
let entry_main_name : string option ref = ref None

(** Is the fn with this module-qualified name the entry `main`?  The rule
    compiled code applies ([Tir_names.entry_main_of_names]): only the entry's
    `needs` clause is a launch request rather than a frame. *)
let is_entry_main (qname : string) : bool =
  qname = Option.value !entry_main_name ~default:"main"

(** Layers of literal [restrict] sites, built once per site (ocap phase 5).
    A memo only: a layer is a pure function of its key, so dropping an entry
    costs one rebuild.  It is emptied at each [eval_module_env] run and when
    it reaches [restrict_layers_cap] entries, so a long REPL session that
    keeps defining functions with restricts cannot grow it without bound. *)
let restrict_layers : (string * int * int * string, value) Hashtbl.t = Hashtbl.create 16
let restrict_layers_cap : int ref = ref 1024
let restrict_layers_count () : int = Hashtbl.length restrict_layers

(** Callback set by the driver (main.ml / REPL) to load a stdlib module
    on demand.  When set, [ensure_module_loaded] calls this to parse,
    desugar, typecheck, and eval the module, populating [module_registry]. *)
let module_loader : (string -> unit) option ref = ref None

(** Ensure a stdlib module has been loaded into [module_registry].
    Idempotent — checks a sentinel key before invoking [module_loader]. *)
let ensure_module_loaded (name : string) : unit =
  let sentinel = name ^ ".__loaded__" in
  if not (Hashtbl.mem module_registry sentinel) then begin
    Hashtbl.replace module_registry sentinel VUnit;
    match !module_loader with
    | Some loader -> (try loader name with _ -> ())
    | None -> ()
  end

(** Module stack for tracking the current module path during eval.
    Updated when entering/leaving [DMod]. Top of stack = innermost module. *)
let module_stack : string list ref = ref []

let current_doc_prefix () =
  match !module_stack with
  | []    -> ""
  | parts -> String.concat "." (List.rev parts) ^ "."

(** Dynamically-scoped override for [effective_module_prefix]: the lexical
    declaring-module prefix captured on the currently-executing closure's
    [VClosure] (its 4th field) when it was CONSTRUCTED, active only while
    [apply_inner]'s [VClosure] arm is evaluating that closure's body.
    [None] outside any active closure application (falls back to the real,
    eager-decl-processing [current_doc_prefix]). [apply_inner] saves the
    prior value, installs the callee's captured prefix, evaluates the body,
    and restores the prior value afterward (exception-safe), so nested
    closure calls correctly layer — an inner closure's own prefix is in
    effect only for the duration of its own body, and the caller's prefix
    (or [None]) is back in effect once it returns. See [VClosure]'s doc
    comment for why this exists (module_stack alone is stale by the time a
    deferred closure body actually runs). *)
let closure_prefix_override : string option ref = ref None

(** The module-qualifying prefix to use at THIS evaluation point for
    constructor-collision qualification: the active closure's own captured
    lexical prefix if we're currently inside one ([closure_prefix_override]),
    else the real, eager-decl-processing [current_doc_prefix]. Consulted by
    [ECon] evaluation, [match_pattern]'s [PatCon] arm, and every [VClosure]
    construction site (to capture the right prefix at closure-creation
    time — itself correct whether that creation is eager, e.g. top-level
    [DFn]/[DImpl] processing, or happens while ALREADY inside another
    closure's body, e.g. a lambda literal written inside a function). *)
let effective_module_prefix () =
  match !closure_prefix_override with
  | Some p -> p
  | None -> current_doc_prefix ()

(** Ocap phase 4, capture (lib/tir/auth_rt.ml [captures] is the compiled
    twin): a function value runs under the authority it was made under.
    [module_init] is true while a module-level declaration's initialiser
    runs (not inside a function it calls: [apply_inner] clears it), where a
    function value captures nothing (design §21). *)
let module_init : bool ref = ref false

let in_module_init (k : unit -> 'a) : 'a =
  let saved = !module_init in
  module_init := true;
  Fun.protect ~finally:(fun () -> module_init := saved) k

(** Ocap phase 6 (dependency grants; lib/tir/auth_rt.ml [grants] is the
    compiled twin).  A grant's frame is the value [VCon (grant_tag, [layer;
    enter])]: [layer] is the package's [Authority.grant_layer], one value per
    package and run ([grant_frame_of]), and [enter] is
    [Authority.enter_grant].  Entering it ([enter_grant_around]) runs code
    under the authority in force intersected with the grant.

    It is also the 5th field of a [VClosure] that runs as one of the
    package's named functions would: a lambda made by the package's
    module-level code, or a package impl method (decision 9, design §21).
    [apply_inner] enters it instead of installing an authority.  The tag is
    compared physically, so no authority value can be taken for it. *)
let grant_tag = "$grant"

(** The grant frame of the module-level code running now ([None] outside a
    granted package's module-level code): what a function value made there
    carries instead of an authority. *)
let init_grant : value option ref = ref None

(** [Authority.foreign_guard], once a grant frame has been built
    ([grant_frame_of]): applied before every extern call ([VForeign]), so C
    code reached under a grant that does not admit [IO.Foreign] is refused
    (the compiled twin is the guard [Auth_rt.grants] puts in front of each
    extern call).  [None] while no grant frame exists, which is always the
    case without a grants file: no grant layer can be in force then, so an
    extern call costs nothing new. *)
let foreign_guard_fn : value option ref = ref None

(** Whether [layer] (physically: [grant_frame_of] builds one per package) is
    in the current slot.  Then entering it again changes nothing (the March
    [Authority.enter_grant] would return the slot as it is), so the call
    skips it: a call inside a granted package costs this walk of one to three
    layers and nothing else. *)
let layer_in_force (layer : value) : bool =
  let rec go = function
    | VCon ("Cons", [ x; rest ]) -> x == layer || go rest
    | _ -> false
  in
  go !Eval_builtins.cap_slot

(** [enter_grant_around], set once [apply] exists (below [framed_call]). *)
let grant_enter_hook : (value -> (unit -> value) -> value) ref = ref (fun _ k -> k ())

(** Nested grants: the named fns of every package a nested grant limits
    (B of an edge A -> B), each with its package's library root.  Filled by
    [granted_call] as the fns are bound, only when nested grants exist;
    looked up physically.  Cleared by [eval_module_env]. *)
let edge_callees : ((value list -> value) * string) list ref = ref []

(** Nested grants: the function values B's module-level `let`s hold (made
    once, for every caller), with B's library root.  A read of one in A's
    code gets A's grant around each call, as the compiled edge wrapper of a
    function-typed module `let` does.  Cleared by [eval_module_env]. *)
let edge_let_values : (value * string) list ref = ref []

let note_edge_let (file : string) (v : value) : unit =
  match v with
  | VClosure _ | VBuiltin _ | VMultiarity _ -> (
    match March_caps.Dep_grants.edges () with
    | [] -> ()
    | es -> (
      match March_caps.Dep_grants.owner_of_file file with
      | Some r when List.exists (fun (e : March_caps.Dep_grants.edge) ->
          e.March_caps.Dep_grants.e_root = r) es ->
        edge_let_values := (v, r) :: !edge_let_values
      | _ -> ()))
  | _ -> ()

(** The frame of a nested grant ([grant_frame_named] on its label), set
    below [grant_frame_of]. *)
let edge_frame_hook : (March_caps.Dep_grants.edge -> env -> value) ref =
  ref (fun _ _ -> VUnit)

(** [v], read at [sp] (a call's callee or a value), as the compiled
    [Auth_rt.edges] retargets the name there: when [orig] (the binding as
    looked up) is a fn of package B and [sp] lies in the code of a package A
    whose own forge.toml grants B, a copy of [v] that enters that grant
    around each call.  Anything else, and everything without nested grants,
    is [v] itself. *)
let edge_read (env : env) (sp : span) (orig : value) (v : value) : value =
  match !edge_callees, !edge_let_values with
  | [], [] -> v
  | owned, lets -> (
    (* The read's own package first (memoised per file): only code of a
       package that grants another pays the search below. *)
    match March_caps.Dep_grants.owner_of_file sp.file with
    | None -> v
    | Some a_root
      when not (List.exists (fun (e : March_caps.Dep_grants.edge) ->
          e.March_caps.Dep_grants.e_granter_root = a_root)
          (March_caps.Dep_grants.edges ())) -> v
    | Some a_root ->
      let owner_of_fn o =
        match List.assq_opt o lets with
        | Some r -> Some r
        | None -> (
          match o with
          | VBuiltin (_, f) -> List.assq_opt f owned
          | VMultiarity ((_, VBuiltin (_, f)) :: _) -> List.assq_opt f owned
          | _ -> None)
      in
      match owner_of_fn orig with
      | Some b_root when b_root <> a_root -> (
        match March_caps.Dep_grants.edge_of ~granter_root:a_root ~callee_root:b_root with
        | None -> v
        | Some e ->
          let frame = lazy (!edge_frame_hook e env) in
          let wrap = function
            | VBuiltin (bn, f) ->
              VBuiltin (bn, fun args -> !grant_enter_hook (Lazy.force frame) (fun () -> f args))
            | VClosure _ as c ->
              VBuiltin ("<edge>", fun args ->
                  !grant_enter_hook (Lazy.force frame) (fun () -> !Eval_prim.apply_hook c args))
            | other -> other
          in
          match v with
          | VMultiarity arms -> VMultiarity (List.map (fun (n, a) -> (n, wrap a)) arms)
          | _ -> wrap v)
      | _ -> v)

(** The authority a function value made here captures. *)
let current_capture () : value option =
  if !module_init then !init_grant else Some !Eval_builtins.cap_slot

(** Run [k] under the authority [a] (no write when it is already in force). *)
let with_authority (a : value) (k : unit -> 'a) : 'a =
  if a == !Eval_builtins.cap_slot then k ()
  else begin
    let saved = !Eval_builtins.cap_slot in
    Eval_builtins.cap_slot := a;
    Fun.protect ~finally:(fun () -> Eval_builtins.cap_slot := saved) k
  end

(** [v], the value of the variable [name] read outside callee position:
    when it is a named fn ([<rec:NAME/ARITY>], the closure every [DFn]
    binds) or a builtin read by its own name, a copy that runs under the
    authority in force here.  Anything else as it is: a lambda captured
    when it was made, a module-level value captures nothing. *)
let capture_named_value (name : string) (v : value) : value =
  let named bname =
    if String.starts_with ~prefix:"<rec:" bname then
      match String.rindex_opt bname '/' with
      | Some slash ->
        let fname = String.sub bname 5 (slash - 5) in
        name = fname || String.ends_with ~suffix:("." ^ fname) name
      | None -> false
    else bname = name
  in
  match v with
  | VBuiltin (bname, f) when not !module_init ->
    if not (named bname) then v
    else
      let a = !Eval_builtins.cap_slot in
      VBuiltin (bname, fun args -> with_authority a (fun () -> f args))
  | VBuiltin (bname, f) ->
    (* Module-level code: nothing is captured, except that a granted
       package's named function value runs under its grant whoever calls it
       (`let reader = File.read`; the compiled twin is the eta lambda
       [Auth_rt.grants] makes of it). *)
    (match !init_grant with
     | Some g when named bname ->
       VBuiltin (bname, fun args -> !grant_enter_hook g (fun () -> f args))
     | _ -> v)
  (* An extern read as a value by a granted package's module-level code
     (`let a = labs`) is the package's C code: it runs under the grant,
     as the compiled eta lambda does. *)
  | VForeign (_, sym, _, _, _) when !module_init -> (
    match !init_grant with
    | Some g -> VBuiltin (sym, fun args -> !grant_enter_hook g (fun () -> !Eval_prim.apply_hook v args))
    | None -> v)
  | _ -> v

(** Set by [EApp] just before it evaluates an [EVar] callee, so the [EVar]
    arm reads it bare (a direct call runs under the caller's authority);
    consumed at once. *)
let callee_var : bool ref = ref false

(* =================================================================
   §2  Tap bus — thread-safe value inspector (Clojure tap> model)
   ================================================================= *)



(** Drain all pending tap values from the queue and return them in FIFO order.
    Thread-safe.  Called by the REPL after each expression evaluation. *)
let tap_drain () : value list =
  Mutex.lock tap_mutex;
  let acc = ref [] in
  while not (Queue.is_empty tap_queue) do
    acc := Queue.pop tap_queue :: !acc
  done;
  Mutex.unlock tap_mutex;
  List.rev !acc

let lookup_doc (key : string) : string option =
  Hashtbl.find_opt doc_registry key





(* [shutdown_requested] moved to eval_prim.ml — the HTTP event loop in
   eval_net.ml polls it, and eval.ml will depend on Eval_net.  Aliasing a
   [ref] shares the same mutable cell, so every existing assignment and read
   (here and in bin/main.ml via [Eval.shutdown_requested]) is unchanged. *)
let shutdown_requested = Eval_prim.shutdown_requested

(* ---- Signal.watch interpreter state ─────────────────────────────────
   One deferred watcher per signal, indexed by a stable code 0-4
   (Term, Int, Hup, Usr1, Usr2 — see stdlib/signal.march, which translates
   the [Sig] enum to these codes before calling [signal_watch]).  The OS
   handler [handle_os_signal] runs at OCaml's safe points and only flips the
   [signal_pending] flag; the scheduler drain (see [run_scheduler]) applies
   the March closure on a normal green-thread stack.  A watcher on Term/Int
   suppresses the default graceful-shutdown for the first delivery; a second
   delivery escapes to shutdown (the escape hatch). *)
let signal_watchers : value option array = Array.make 5 None
let signal_pending  : bool array          = Array.make 5 false
let signal_seen     : bool array          = Array.make 5 false

(** Map a stable signal code (0-4) to its OCaml OS signal number. *)
let signal_os_of_code = function
  | 0 -> Sys.sigterm | 1 -> Sys.sigint | 2 -> Sys.sighup
  | 3 -> Sys.sigusr1 | 4 -> Sys.sigusr2
  | _ -> invalid_arg "signal_os_of_code"

(** Map an incoming OS signal number to our stable code, or [-1] if unknown. *)
let signal_code_of_os n =
  if n = Sys.sigterm then 0 else if n = Sys.sigint then 1
  else if n = Sys.sighup then 2 else if n = Sys.sigusr1 then 3
  else if n = Sys.sigusr2 then 4 else -1

(** OS signal handler.  Async-context-safe: only writes flag arrays (OCaml
    defers delivery to safe points, so no true async re-entrancy).  Never
    allocates or runs March code here — the drain does that. *)
let handle_os_signal (osnum : int) : unit =
  let code = signal_code_of_os osnum in
  if code >= 0 then
    match signal_watchers.(code) with
    | Some _ ->
      (* Watched: defer to the scheduler drain.  Term/Int escape to shutdown
         only on a second delivery. *)
      if signal_seen.(code) && (code = 0 || code = 1) then
        shutdown_requested := true;
      signal_pending.(code) <- true;
      signal_seen.(code)    <- true
    | None ->
      (* Unwatched: Term/Int fall back to graceful shutdown.  Hup/Usr1/Usr2
         handlers are only installed while watched (removed on unwatch), so
         this branch runs for Term/Int in practice.  Graceful shutdown needs
         a loop that polls the flag; with none running (plain compute in
         `main`), or on a second delivery, exit the way the default action
         does in compiled code — the flag alone left Ctrl+C and `timeout`
         unable to stop an interpreted program. *)
      if code = 0 || code = 1 then begin
        if !Eval_prim.shutdown_consumers = 0 || !shutdown_requested then
          exit (128 + if code = 0 then 15 else 2);
        shutdown_requested := true
      end

(* ---- Logger global state ───────────────────────────────────────────
   Logger v2 keeps richer field values (Int, Float, Bool, Atom, String,
   Null) so structured formatters (JSON, logfmt) can preserve types
   instead of stringifying everything.  The v1 flat (string * string)
   context stays accessible via shim — v1 `with_context` writes a
   `LogStr` field; v1 `get_context` lossily reads back as strings. *)


(* Sequential-fallback cutoff for List.pmap/pfilter/preduce, set by
   bin/main.ml from --pmap-threshold (default 1024). *)
let pmap_threshold_value : int ref = ref 1024






(* Moved to eval_prim.ml; re-exported here so [Eval.http_fetch_hook] keeps
   working for existing call sites (the js_of_ocaml build installs it).
   Aliasing a [ref] shares the same mutable cell. *)
let http_fetch_hook = Eval_prim.http_fetch_hook
let call_return_hook = Eval_prim.call_return_hook




(** Ordered list of pids spawned by [spawn_from_spec], in start order.
    Shutdown iterates this in reverse (last started = first stopped). *)
let app_spawn_order : int list ref = ref []





(** [ring_drop_newest r n] drops the n most-recent entries (logical indices 0..n-1).
    Used by replay to discard frames newer than the cursor.
    Clamps: if n >= rb_size, clears the buffer. *)
let ring_drop_newest r n =
  if n <= 0 then ()
  else if n >= r.rb_size then (r.rb_head <- 0; r.rb_size <- 0)
  else begin
    r.rb_head <- ((r.rb_head - n) + r.rb_cap * 2) mod r.rb_cap;
    r.rb_size <- r.rb_size - n
  end


type actor_inst_snapshot = {
  ais_name  : string;
  ais_state : value;
  ais_alive : bool;
  ais_terminal_reason : monitor_down_reason;
  ais_authority : value;
  (** ocap phase 4: the instance's [ai_authority], so a restored actor keeps
      the authority it was spawned under (nothing ever widens). *)
}

type actor_state_snapshot = {
  ass_defs      : (string * (actor_def * env ref)) list;
  ass_instances : (int * actor_inst_snapshot) list;
  ass_next_pid  : int;
}

type trace_frame = {
  tf_expr   : expr;
  tf_env    : env;
  tf_result : value option;
  tf_exn    : string option;
  tf_actor  : actor_state_snapshot;
  tf_span   : span;
  tf_depth  : int;
}

type actor_msg_event = {
  ame_pid          : int;
  ame_actor_name   : string;
  ame_msg          : value;
  ame_state_before : value;
  ame_state_after  : value option;   (* None if handler raised *)
  ame_frame_idx    : int;            (* trace ring index at time of dispatch *)
}

(** Stepping mode for an editor-driven (DAP) debug session.
    The [int] payloads record the call depth captured when the step was
    requested, so step-over/step-out know which frame to return to. *)
type step_mode =
  | Run                  (* continue until a breakpoint is hit *)
  | Pause                (* stop at the next evaluated expression *)
  | StepInto             (* stop at the next source line, descending into calls *)
  | StepOver of int      (* stop at the next line at depth <= captured depth *)
  | StepOut  of int      (* stop once depth < captured depth *)

type debug_ctx = {
  dc_trace         : trace_frame ring;
  mutable dc_pos   : int;       (* navigation cursor; 0 = most recent *)
  mutable dc_enabled : bool;
  mutable dc_depth : int;       (* current call depth *)
  mutable dc_on_dbg : (env -> unit) option;
  mutable dc_actor_log : actor_msg_event list;  (* per-actor message history *)
  (* ---- Editor-driven stepping (DAP). Unused by the terminal REPL debugger. ---- *)
  mutable dc_breakpoints : (string * int, unit) Hashtbl.t;
  (* Active breakpoints keyed by (file, 1-indexed line). *)
  mutable dc_step : step_mode;
  (* Current stepping intent; consulted on every evaluated expression. *)
  mutable dc_on_pause : (env -> span -> unit) option;
  (* Called when execution should stop; blocks the eval thread until the
     controller assigns the next [dc_step] and resumes. None = no pausing. *)
  mutable dc_last_line : (string * int) option;
  (* Last (file,line) we stopped on — suppresses re-stopping on the same
     source line as evaluation walks its sub-expressions. *)
}

(** Snapshot the current actor state. Deep-copies mutable fields. *)
let snapshot_actors () : actor_state_snapshot =
  let defs = Hashtbl.fold (fun name (def, env_r) acc ->
      (name, (def, ref !env_r)) :: acc
    ) actor_defs_tbl [] in
  let instances = Hashtbl.fold (fun pid (inst : actor_inst) acc ->
      let snap = { ais_name  = inst.ai_name;
                   ais_state = inst.ai_state;
                   ais_alive = inst.ai_alive;
                   ais_terminal_reason = inst.ai_terminal_reason;
                   ais_authority = inst.ai_authority } in
      (pid, snap) :: acc
    ) actor_registry [] in
  { ass_defs = defs; ass_instances = instances; ass_next_pid = !next_pid }

(** Restore actor state from a snapshot. *)
let restore_actors (snap : actor_state_snapshot) : unit =
  Hashtbl.reset actor_defs_tbl;
  List.iter (fun (name, (def, env_r)) ->
      Hashtbl.add actor_defs_tbl name (def, env_r)
    ) snap.ass_defs;
  Hashtbl.reset actor_registry;
  List.iter (fun (pid, s) ->
      match Hashtbl.find_opt actor_defs_tbl s.ais_name with
      | None -> ()
      | Some (def, env_r) ->
        let inst = { ai_name     = s.ais_name;
                     ai_def      = def;
                     ai_env_ref  = env_r;
                     (* The authority it was spawned under, never the
                        launch's: a restore must not widen it. *)
                     ai_authority = s.ais_authority;
                     (* A snapshot does not carry init arguments (D24): a
                        restored instance restarts under its supervisor with
                        none, which is the pre-D24 behaviour for every actor
                        whose init takes none. *)
                     ai_init_args = [];
                     ai_state    = s.ais_state;
                     ai_alive    = s.ais_alive;
                     ai_terminal_reason = s.ais_terminal_reason;
                     ai_monitors = [];
                     ai_mailbox  = Queue.create ();
                     ai_draining = false; ai_self_stop = None; ai_blocked = false;
                     ai_supervisor = None;
                     ai_restart_count = [];
                     ai_epoch = 0;
                     ai_resources = [];
                     ai_linear_values = [];
                     ai_mbox_limit = 0;
                     ai_mbox_policy = 0;
                 ai_slices = 0; ai_msgs_in = 0; ai_msgs_out = 0 } in
        Hashtbl.add actor_registry pid inst
    ) snap.ass_instances;
  next_pid := snap.ass_next_pid

(** Module-level debug context. None = no overhead. *)
let debug_ctx : debug_ctx option ref = ref None

(* =================================================================
   §3  Exceptions
   ================================================================= *)


(* [Eval_error] moved to eval_prim.ml; rebound here so [Eval.Eval_error]
   stays matchable at existing call sites. *)
exception Eval_error = Eval_prim.Eval_error

(** Bounded consolation diagnostic for task 7 of the 2026-08-03
    refinement-followups-seven plan (see
    specs/progress/2026-08-0*-interface-method-names-qualifiability-disposition.md).

    Interface method names are not module-qualifiable: `Foo.greet(1)` never
    resolves, even when `Foo` declares `interface Greeter do fn greet : ... end`
    and greet is dispatched via `impl`, because dispatch works through the
    unqualified name, not module-member lookup — see [lookup]'s
    `strip_lookup` fallback below, whose terminal case raises exactly
    `Eval_error ("unbound variable: " ^ name)` for this shape. Making that
    resolve is a dispatch-side redesign (see the todo this task closed for
    why the naive fix — teaching [Desugar.collect_direct_names] about method
    names — was measured to regress working code and silently re-vacuate the
    accept/t126 and accept/t127 corpus witnesses). This function does NOT
    change resolution: it only recognizes the exact failure shape after the
    fact and appends a note suggesting the working spelling. Called from
    [bin/main.ml]'s [Eval_error] handler, which has no other access to the
    desugared module tree once evaluation has already unwound.

    [module_ast] is the desugared top-level module. On a dotted unbound-name
    failure `"unbound variable: Mod.method"`, this walks every module
    (top-level and nested [DMod]) whose own name matches the last path
    segment before [method] and checks whether it declares an interface with
    a method by that name. If so, returns a note; otherwise [None] — including
    for a genuinely unbound name, which must fall through unchanged. *)
let interface_method_hint (module_ast : module_) (msg : string) : string option =
  let prefix = "unbound variable: " in
  let plen = String.length prefix in
  if String.length msg <= plen || String.sub msg 0 plen <> prefix then None
  else
    let name = String.sub msg plen (String.length msg - plen) in
    match String.rindex_opt name '.' with
    | None -> None
    | Some i ->
      let mod_path = String.sub name 0 i in
      let member = String.sub name (i + 1) (String.length name - i - 1) in
      (* Last path segment, matching [lookup]'s own [strip_lookup] fallback
         which progressively strips leading module components. *)
      let last_segment =
        match String.rindex_opt mod_path '.' with
        | None -> mod_path
        | Some j -> String.sub mod_path (j + 1) (String.length mod_path - j - 1)
      in
      let find_in_decls decls =
        List.find_map
          (function
            | DInterface (idef, _) ->
              if List.exists
                   (fun (m : method_decl) -> m.md_name.txt = member)
                   idef.iface_methods
              then Some idef.iface_name.txt
              else None
            | _ -> None)
          decls
      in
      let rec search this_name decls =
        let here =
          if this_name = last_segment || this_name = mod_path then
            match find_in_decls decls with
            | Some iface_name -> Some (this_name, iface_name)
            | None -> None
          else None
        in
        match here with
        | Some _ -> here
        | None ->
          List.find_map
            (function
              | DMod (nested_name, _, inner, _) -> search nested_name.txt inner
              | _ -> None)
            decls
      in
      (match search module_ast.mod_name.txt module_ast.mod_decls with
       | None -> None
       | Some (found_mod, iface_name) ->
         Some (Printf.sprintf
                 "\nnote: `%s` is a method of interface `%s` declared in module `%s` — interface methods aren't module-qualifiable (dispatch resolves the bare name, not the qualified one). Call it as `%s(...)` instead of `%s(...)`."
                 member iface_name found_mod member name))


(** Raised when an actor/task's reduction budget is exhausted. *)
exception Yield


type march_frame = {
  mf_name : string;
  mf_file : string;
  mf_line : int;
  mf_span : March_ast.Ast.span;
      (** the whole call expression, for a source excerpt with a caret *)
}

(** Per-evaluation March call stack.  Single-threaded (cooperative scheduling
    via Yield, no true parallelism during evaluation), so a plain ref is safe. *)
let march_stack : march_frame list ref = ref []

let march_stack_push (name : string) (sp : span) : unit =
  march_stack := { mf_name = name; mf_file = sp.file; mf_line = sp.start_line; mf_span = sp }
                 :: !march_stack

let march_stack_pop () : unit =
  match !march_stack with _ :: rest -> march_stack := rest | [] -> ()

let get_march_stack () : march_frame list = !march_stack

(** Called when a message handler of an actor nobody supervises raises: the
    actor's name, the message it was handling, its state at the time, the
    frames of the handler's own call stack (most recent first) and the
    exception.  The interpreter otherwise drops such a crash without a word
    (the actor is dead, the program carries on), so the driver installs a
    report here.  A no-op by default (the REPL, tests, the LSP). *)
let actor_crash_hook :
  (actor:string -> tag:string -> args:Eval_types.value list -> state:Eval_types.value
   -> frames:march_frame list -> exn -> unit) ref =
  ref (fun ~actor:_ ~tag:_ ~args:_ ~state:_ ~frames:_ _ -> ())

let clear_march_stack () : unit = march_stack := []

let () = Eval_prim.march_stack_mark := (fun () ->
    let saved = !march_stack in
    fun () -> march_stack := saved)

(** Global reduction context — None means reduction counting is disabled. *)
let reduction_ctx : March_scheduler.Scheduler.reduction_ctx option ref = ref None

(** Enable/disable reduction counting for the evaluator. *)
let set_reduction_counting (enabled : bool) : unit =
  if enabled then
    reduction_ctx := Some (March_scheduler.Scheduler.create_reduction_ctx ())
  else
    reduction_ctx := None

(** Arm the reduction counter with an explicit budget, for callers that want a
    HARD step ceiling rather than the scheduler's per-quantum preemption:
    compile-time witness validation (lib/refinecheck/witness.ml) executes
    counterexample candidates, which may be arbitrary user code, and needs
    divergence to surface as [Yield] instead of hanging the compiler.
    Returns the reductions actually consumed since the arming, so a caller can
    charge a wall budget across many runs. *)
let arm_reduction_budget (budget : int) : unit =
  set_reduction_counting true;
  match !reduction_ctx with
  | Some ctx -> ctx.March_scheduler.Scheduler.remaining <- budget
  | None -> ()

let reductions_used (budget : int) : int =
  match !reduction_ctx with
  | Some ctx -> budget - max 0 ctx.March_scheduler.Scheduler.remaining
  | None -> 0

(** Reset the reduction budget (call between scheduling quanta). *)
let check_reductions () : unit =
  match !reduction_ctx with
  | Some ctx ->
    if March_scheduler.Scheduler.tick ctx then
      raise Yield
  | None -> ()

(* Moved to eval_prim.ml; re-exported so [Eval.eval_error] keeps working. *)
let eval_error = Eval_prim.eval_error

(** Diagnostics: report a crash caught at a runtime boundary (the actor loop,
    the top level) to the crash observers, before that boundary acts on it.
    [exn] is what escaped.  Its frames are still on [march_stack] (a panic
    leaves them for the backtrace), but each names the CALLEE at its call
    site; they are re-paired into the compiled runtime's shape, where a frame
    names the function the line is in, and [outer] names the outermost one
    ("main", or the actor handler).  [base] is the stack depth at the
    boundary's entry: an actor handler runs inside whatever pumped the
    scheduler, whose frames are not the actor's.  The message drops the "panic: " /
    "todo: " prefix the builtins add, as the compiled report carries the bare
    message. *)
let diag_report_crash ?(base = 0) ~(kind : int) ~(pid : int) ~(supervised : bool)
    ~(outer : string) (exn : exn) : unit =
  if !Eval_prim.diag_observers <> [] && not !Eval_prim.diag_dispatching then begin
    let raw = match exn with
      | Eval_error m -> m
      | Match_failure m -> "match failure — " ^ m
      | Assert_failure m -> m
      | e -> Printexc.to_string e
    in
    let strip prefix s =
      if String.starts_with ~prefix s then
        String.sub s (String.length prefix) (String.length s - String.length prefix)
      else s
    in
    let msg = strip "todo: " (strip "panic: " raw) in
    (* A stdlib file as "stdlib/<name>.march", as the compiled backend names
       it (March_tir.Provenance.display_file; this library does not link
       march_tir). *)
    let display_file file =
      if Filename.basename (Filename.dirname file) = "stdlib"
      then "stdlib/" ^ Filename.basename file else file in
    let ctx = match exn, !Eval_prim.diag_raise_ctx with
      | Eval_error m, Some (m', c) when m = m' -> c
      | _ -> !Eval_prim.diag_ctx
    in
    let rec take n = function
      | x :: rest when n > 0 -> x :: take (n - 1) rest
      | _ -> []
    in
    let stack = take (List.length !march_stack - base) !march_stack in
    let rec pair = function
      | [] -> []
      | [f] -> [(outer, f)]
      | f :: (g :: _ as rest) -> (g.mf_name, f) :: pair rest
    in
    (* The innermost frames inside the prelude's panic/todo/unreachable
       wrappers are the panic machinery, as march_panic's are compiled. *)
    let rec drop_prelude = function
      | (_, f) :: rest when Filename.basename f.mf_file = "prelude.march" ->
        drop_prelude rest
      | l -> l
    in
    let frames =
      List.filter_map (fun (name, f) ->
          if f.mf_file = "<none>" || f.mf_line <= 0 then None
          else Some (VCon ("DiagFrame",
                           [VString name; VString (display_file f.mf_file);
                            VInt f.mf_line])))
        (drop_prelude (pair stack))
    in
    let lst = List.fold_right (fun v acc -> VCon ("Cons", [v; acc]))
        frames (VCon ("Nil", [])) in
    (* The panic's call site, as the compiled backend records it
       (march_panic_site): the innermost call outside the prelude, when it is
       a call to panic / todo / unreachable.  A panic raised inside a prelude
       helper (unwrap, ...) has none. *)
    let site =
      match List.find_opt (fun f ->
          Filename.basename f.mf_file <> "prelude.march") stack with
      | Some f when List.mem f.mf_name ["panic"; "todo"; "unreachable"]
                    && f.mf_file <> "<none>" && f.mf_line > 0 ->
        Some (display_file f.mf_file, f.mf_line)
      | _ -> None
    in
    Eval_prim.diag_dispatch ~kind ~msg ~frames:lst ~pid ~supervised ~ctx ~site
  end





(** Try to match [v] against [pat].
    Returns [Some bindings] on success, [None] on failure.
    Bindings are accumulated in reverse order (callers reverse or prepend).

    This is the operational semantics of Core March's pattern-matching
    relation `match(Pat…)` — see `specs/lang/core-march.md` §4.3. Each arm
    below is annotated with the spec rule it implements. *)
let rec match_pattern (v : value) (pat : pattern) : (string * value) list option =
  match pat, v with
  | PatWild _, _ -> Some []  (* match(PatWild) — §4.3 *)

  | PatVar n, _ -> Some [(n.txt, v)]  (* match(PatVar) — §4.3 *)

  | PatLit (LitInt i, _),    VInt j    when i = j   -> Some []  (* match(PatLit) — §4.3 *)
  | PatLit (LitFloat f, _),  VFloat g  when f = g   -> Some []  (* match(PatLit) — §4.3 *)
  | PatLit (LitString s, _), VString t when s = t   -> Some []  (* match(PatLit) — §4.3 *)
  | PatLit (LitBool b, _),   VBool c   when b = c   -> Some []  (* match(PatLit) — §4.3 *)
  | PatLit (LitAtom a, _),   VAtom b   when a = b   -> Some []  (* match(PatLit) — §4.3 *)
  | PatLit _,                _                       -> None    (* match(PatLit) — §4.3 *)

  | PatCon (n, pats), VCon (tag, args) ->  (* match(PatCon) — §4.3 *)
    (* Strip any type qualifier from the pattern name before comparing so that
       both Result.Ok(x) and Ok(x) match VCon("Ok", …) at runtime. *)
    let bare_pat = match String.rindex_opt n.txt '.' with
      | Some i -> String.sub n.txt (i + 1) (String.length n.txt - i - 1)
      | None   -> n.txt
    in
    (* Apply the SAME collision qualification [ECon] evaluation applies at
       construction time (see [effective_module_prefix] and
       [colliding_ctor_type_by_module]'s doc comments), so a bare pattern
       written inside a colliding type's OWN declaring module — e.g. a
       `Shared` arm inside DcA's own `impl Speak(Thing)` body — compares
       correctly against a `VCon("DcA.Thing.Shared", …)` value, while a
       non-colliding bare pattern anywhere else stays byte-identical to
       before this table existed.

       A DOTTED written name is NOT necessarily already resolved: the
       documented, spec'd qualified-pattern syntax (specs/lang/pattern-
       matching.md "Qualified Constructor Patterns", `Http.Ok(resp)` /
       `Json.Ok(data)`) writes a MODULE prefix, not the declaring TYPE's own
       name — construction-side qualification produces a 3-segment
       "module.Type.Ctor" tag (see the `Some short_type_name` arm just
       below), so a 2-segment "module.Ctor" pattern can never equal it via a
       bare string comparison (P0: builtin-ctor-collision-gap, 2026-07-22).
       Try the pattern's own qualifier as a MODULE prefix first (mirrors
       construction exactly); only fall back to the old "already a plain
       Type.Ctor reference, no such module" behavior when that lookup
       misses — e.g. `List.Cons` (List is a type, not a module: no
       [colliding_shared_ctor_type] entry keyed by prefix "List." exists)
       stays byte-identical. *)
    let qualified_pat =
      match String.rindex_opt n.txt '.' with
      | Some i ->
        let qual = String.sub n.txt 0 i ^ "." in
        (match colliding_shared_ctor_type qual bare_pat with
         | Some short_type_name -> qual ^ short_type_name ^ "." ^ bare_pat
         | None -> bare_pat)
      | None ->
        let prefix = effective_module_prefix () in
        match colliding_shared_ctor_type prefix bare_pat with
        | Some short_type_name -> prefix ^ short_type_name ^ "." ^ bare_pat
        | None -> bare_pat
    in
    if qualified_pat <> strip_msg_qual tag then None
    else if List.length pats <> List.length args then None
    else match_list pats args

  | PatCon _, _ -> None  (* match(PatCon) — §4.3 *)

  | PatAtom (a, pats, _), VAtom b when a = b && pats = [] -> Some []  (* match(PatAtom) nullary — §4.3 *)
  | PatAtom (a, pats, _), VCon (tag, args) when a = tag ->             (* match(PatAtom) payload — §4.3 *)
    if List.length pats <> List.length args then None
    else match_list pats args
  | PatAtom _, _ -> None  (* match(PatAtom) — §4.3 *)

  | PatTuple ([], _), VUnit -> Some []  (* match(PatTuple) k=0 alias to VUnit — §4.3 *)
  | PatTuple (pats, _), VTuple vs ->    (* match(PatTuple) — §4.3 *)
    if List.length pats <> List.length vs then None
    else match_list pats vs

  | PatTuple _, _ -> None  (* match(PatTuple) — §4.3 *)

  | PatRecord (fields, _), VRecord record_fields ->  (* match(PatRecord) — §4.3 *)
    let bindings = List.fold_left (fun acc (fname, fpat) ->
        match acc with
        | None -> None
        | Some bs ->
          match List.assoc_opt fname.txt record_fields with
          | None -> None
          | Some fv ->
            match match_pattern fv fpat with
            | None -> None
            | Some new_bs -> Some (new_bs @ bs)
      ) (Some []) fields in
    bindings

  | PatRecord _, _ -> None  (* match(PatRecord) — §4.3 *)

  | PatAs (inner, alias, _), _ ->  (* match(PatAs) — §4.3 *)
    (match match_pattern v inner with
     | None -> None
     | Some bs -> Some ((alias.txt, v) :: bs))

  | PatOr (alts, _), _ ->  (* match(PatOr) — §4.3, first matching alternative wins *)
    let rec try_alts = function
      | [] -> None
      | p :: rest ->
        (match match_pattern v p with
         | Some bs -> Some bs
         | None -> try_alts rest)
    in
    try_alts alts

(** Match a list of patterns against a list of values. *)
and match_list (pats : pattern list) (vs : value list) : (string * value) list option =
  List.fold_left2 (fun acc p v ->
      match acc with
      | None -> None
      | Some bs ->
        match match_pattern v p with
        | None -> None
        | Some new_bs -> Some (new_bs @ bs)
    ) (Some []) pats vs

(* =================================================================
   §4  Built-in environment
   ================================================================= *)

(* [ctor_qualified_type_tbl] and [dispatch_type_name_of_value] live in
   Eval_runtime, beside [type_name_of_value], so the `to_json` builtin can
   route by a colliding value's qualified type too. *)

(** Register every constructor of a [TDVariant] type in [ctor_type_tbl]
    (bare, as always) and, when [name_txt]'s short name collides (per
    [type_collision_set]), ALSO in [ctor_qualified_type_tbl] under the
    current [module_stack]-derived qualified name. Shared by every [DType]/
    [DAlwaysLinearType] eval site so the qualification rule can't drift
    between them. *)
let register_type_ctors ?(decl_file = "") (name_txt : string) (variants : variant list) : unit =
  let shadow_id =
    if !module_stack = [] then entry_shadow_identity name_txt decl_file else None in
  List.iter (fun (v : variant) ->
      (* The entry module's own variant named like a builtin ADT: its
         constructors dispatch by its identity ([entry_shadow_identity]).  A
         constructor spelled like the builtin's (`Some`) cannot tell which
         type a bare-tagged value has, so it is ambiguous instead. *)
      (match shadow_id with
       | Some id ->
         if Hashtbl.mem ctor_type_tbl v.var_name.txt then
           Hashtbl.replace ambiguous_ctor_tags v.var_name.txt ()
         else Hashtbl.replace ctor_qualified_type_tbl v.var_name.txt id
       | None -> ());
      (* A constructor name two types declare cannot tell the interpreter
         which type a bare-tagged value belongs to: [find_impl_for] must not
         trust its qualified type. *)
      (match Hashtbl.find_opt ctor_type_tbl v.var_name.txt with
       | Some prev when prev <> name_txt ->
         Hashtbl.replace ambiguous_ctor_tags v.var_name.txt ()
       | _ -> ());
      Hashtbl.replace ctor_type_tbl v.var_name.txt name_txt;
      if not (List.mem (name_txt, List.length v.var_args)
                (Hashtbl.find_all ctor_arity_tbl v.var_name.txt)) then
        Hashtbl.add ctor_arity_tbl v.var_name.txt (name_txt, List.length v.var_args);
      Hashtbl.replace variant_ctor_names v.var_name.txt ();
      if is_colliding_type_name name_txt then begin
        let module_prefix = current_doc_prefix () in
        let qualified_type = module_prefix ^ name_txt in
        Hashtbl.replace ctor_qualified_type_tbl v.var_name.txt qualified_type;
        (* When this specific ctor is ALSO collision-shared (see
           [colliding_ctor_type_by_module]), [ECon] construction now
           produces a VCon carrying the fully-qualified tag
           "<module>.<type>.<ctor>" instead of the bare ctor name — register
           that exact tag too, in BOTH tables, so [type_name_of_value] /
           [dispatch_type_name_of_value] can still resolve a value carrying
           it (general-interface dispatch, Eq/Ord/Show/Hash, JSON, …). The
           bare-keyed entries above are left untouched: a NON-shared ctor of
           this same colliding type (e.g. "OnlyA") stays bare at
           construction time, so its bare registration is still what gets
           looked up. *)
        if colliding_shared_ctor_type module_prefix v.var_name.txt <> None then begin
          let qualified_tag = qualified_type ^ "." ^ v.var_name.txt in
          Hashtbl.replace ctor_type_tbl qualified_tag name_txt;
          Hashtbl.replace ctor_qualified_type_tbl qualified_tag qualified_type
        end
      end
    ) variants

(* Moved to eval_prim.ml; re-exported here (same mutable cell). *)
let iface_dispatch_hook = Eval_prim.iface_dispatch_hook


(** Pretty-print a value with indented multi-line layout when the flat
    representation exceeds [width] characters.
    Truncates collections longer than [max_items] with "... (N more)". *)
let value_to_string_pretty ?(width=80) ?(max_items=50) ?(max_depth=6) v =
  let flat = value_to_string v in
  if String.length flat <= width then flat
  else
    let indent n = String.make n ' ' in
    let truncate_list items pp_item depth =
      let n = List.length items in
      if n <= max_items then
        List.map (pp_item depth) items
      else
        let shown = List.filteri (fun i _ -> i < max_items) items in
        List.map (pp_item depth) shown
        @ [Printf.sprintf "... (%d more)" (n - max_items)]
    in
    let truncate_fields fields pp_field depth =
      let n = List.length fields in
      if n <= max_items then
        List.map (pp_field depth) fields
      else
        let shown = List.filteri (fun i _ -> i < max_items) fields in
        List.map (pp_field depth) shown
        @ [Printf.sprintf "... (%d more fields)" (n - max_items)]
    in
    let rec pp depth v =
      if depth >= max_depth then "<...>" else
      let flat_v = value_to_string v in
      if String.length flat_v <= width - depth * 2 then flat_v
      else match v with
      | VRecord fields ->
        let fields = sorted_record_fields fields in
        let pad = indent (depth * 2 + 2) in
        let close_pad = indent (depth * 2) in
        let strs = truncate_fields fields
          (fun d (k, fv) -> k ^ ": " ^ pp (d + 1) fv) depth in
        "{ " ^ String.concat ("\n" ^ pad ^ ", ") strs
        ^ "\n" ^ close_pad ^ "}"
      | VTuple vs ->
        let pad = indent (depth * 2 + 2) in
        let close_pad = indent (depth * 2) in
        "( " ^ String.concat ("\n" ^ pad ^ ", ") (List.map (pp (depth + 1)) vs)
        ^ "\n" ^ close_pad ^ ")"
      | VCon ("Nil", []) -> "[]"
      | VCon ("Cons", _) as lv when is_list_value lv ->
        let elems = list_elems [] lv in
        let pad = indent (depth * 2 + 2) in
        let close_pad = indent (depth * 2) in
        let strs = truncate_list elems (fun d e -> pp d e) (depth + 1) in
        "[ " ^ String.concat ("\n" ^ pad ^ ", ") strs
        ^ "\n" ^ close_pad ^ "]"
      | VCon (tag, args) when args <> [] ->
        let pad = indent (depth * 2 + 2) in
        let close_pad = indent (depth * 2) in
        display_tag tag ^ "(\n" ^ pad
        ^ String.concat ("\n" ^ pad ^ ", ") (List.map (pp (depth + 1)) args)
        ^ "\n" ^ close_pad ^ ")"
      | _ -> flat_v
    in
    pp 0 v


type actor_info = {
  ai_pid       : int;
  ai_name      : string;
  ai_alive     : bool;
  ai_state_str : string;
  (** Distinct from actor_inst.ai_state which is a [value]. *)
}

let increment_epoch pid =
  match Hashtbl.find_opt actor_registry pid with
  | None -> ()
  | Some inst -> inst.ai_epoch <- inst.ai_epoch + 1

let list_actors () =
  Hashtbl.fold (fun pid (inst : actor_inst) acc ->
    { ai_pid       = pid;
      ai_name      = inst.ai_name;
      ai_alive     = inst.ai_alive;
      ai_state_str = value_to_string inst.ai_state }
    :: acc
  ) actor_registry []
  |> List.sort (fun a b -> compare a.ai_pid b.ai_pid)

(* =================================================================
   §5  Phase 1: Monitors, Links, and crash_actor (must precede base_env)
   ================================================================= *)




(* Moved to eval_prim.ml; re-exported here (same mutable cells). *)
let eval_expr_hook = Eval_prim.eval_expr_hook
let run_scheduler_hook = Eval_prim.run_scheduler_hook
let apply_hook = Eval_prim.apply_hook

(* =================================================================
   §6  FFI extern stub table
   ================================================================= *)

(** Table of OCaml-side stubs for extern functions.
    Key: (lib_name, symbol_name).
    On interpreter path we don't dlopen; instead we register known
    math/libc symbols here so that `extern "c"` and `extern "m"` blocks
    work without a C runtime call. *)
let foreign_stubs : (string * string, value list -> value) Hashtbl.t =
  let t = Hashtbl.create 32 in
  let reg lib sym f = Hashtbl.replace t (lib, sym) f in
  (* libc / libm math — single-float functions *)
  let f1 name ocaml_fn =
    List.iter (fun lib -> reg lib name (function
        | [VFloat x] -> VFloat (ocaml_fn x)
        | [VInt x]   -> VFloat (ocaml_fn (float_of_int x))
        | _ -> eval_error "extern %s: expected one numeric argument" name))
      ["c"; "m"; "libm"; "libc"; "libm.so"; "libc.so"] in
  let f2 name ocaml_fn =
    List.iter (fun lib -> reg lib name (function
        | [VFloat a; VFloat b] -> VFloat (ocaml_fn a b)
        | [VInt   a; VFloat b] -> VFloat (ocaml_fn (float_of_int a) b)
        | [VFloat a; VInt   b] -> VFloat (ocaml_fn a (float_of_int b))
        | [VInt   a; VInt   b] -> VFloat (ocaml_fn (float_of_int a) (float_of_int b))
        | _ -> eval_error "extern %s: expected two numeric arguments" name))
      ["c"; "m"; "libm"; "libc"; "libm.so"; "libc.so"] in
  f1 "sqrt"  sqrt;
  f1 "cbrt"  (fun x -> Float.cbrt x);
  f1 "exp"   exp;
  f1 "exp2"  (fun x -> Float.exp2 x);
  f1 "log"   log;
  f1 "log2"  (fun x -> Float.log2 x);
  f1 "log10" log10;
  f1 "sin"   sin;
  f1 "cos"   cos;
  f1 "tan"   tan;
  f1 "asin"  asin;
  f1 "acos"  acos;
  f1 "atan"  atan;
  f1 "sinh"  sinh;
  f1 "cosh"  cosh;
  f1 "tanh"  tanh;
  f1 "fabs"  abs_float;
  f1 "ceil"  ceil;
  f1 "floor" floor;
  f1 "round" Float.round;
  f1 "trunc" (fun x -> Float.of_int (int_of_float x));
  f2 "pow"   ( ** );
  f2 "fmod"  mod_float;
  f2 "atan2" atan2;
  f2 "hypot" hypot;
  f2 "fmin"  Float.min;
  f2 "fmax"  Float.max;
  (* puts: print string + newline, return length *)
  List.iter (fun lib ->
    reg lib "puts" (function
      | [VString s] -> capture_writeln s; VInt (String.length s + 1)
      | _ -> eval_error "extern puts: expected String"))
    ["c"; "libc"; "libc.so"];
  t

(* ------------------------------------------------------------------ *)
(* Dynamic FFI (Phase 4): dlopen + fixed-arity trampoline for primitive *)
(* externs not covered by the static foreign_stubs table above.         *)
(* Interpreter-only; primitives only (Int/Bool args, Int/Bool/Float ret).*)
(* ------------------------------------------------------------------ *)
external _ffi_dlopen    : string -> nativeint = "march_eval_dlopen"
external _ffi_dlsym     : nativeint -> string -> nativeint = "march_eval_dlsym"
external _ffi_dyncall_i : nativeint -> int64 array -> int -> int64 = "march_eval_dyncall_i"
external _ffi_dyncall_d : nativeint -> int64 array -> int -> float = "march_eval_dyncall_d"
external _ffi_dyncall_fi : nativeint -> int64 array -> int -> float array -> int -> int64 = "march_eval_dyncall_fi"
external _ffi_dyncall_fd : nativeint -> int64 array -> int -> float array -> int -> float = "march_eval_dyncall_fd"
(* Gap 1: open a user FFI shim .so into the interpreter's symbol space. *)
external _ffi_dlopen_extra : string -> unit = "march_eval_dlopen_extra"

(** Thunk returning the path to the runtime .so holding FFI symbols; set by the
    driver (bin/main.ml).  Called lazily on the first extern call so non-FFI
    programs never pay the .so build cost.  Default/None ⇒ resolve from
    already-loaded libs (RTLD_DEFAULT). *)
let ffi_runtime_so : (unit -> string option) ref = ref (fun () -> None)
(* Gap 1: optional path to a pre-compiled user shim .so (from forge.toml [ffi]
   sources, or --ffi-so).  Set by bin/main.ml before run_module when ffi_c_files
   are present.  Loaded lazily alongside the runtime .so. *)
let ffi_shim_so : string option ref = ref None
let _ffi_handle : nativeint option ref = ref None
(* The FFI ABI version this build expects; must equal MARCH_FFI_ABI_VERSION in
   runtime/march_ffi.h.  Verified against the dlopened runtime at load time. *)
let _ffi_abi_expected = 1
let _ffi_get_handle () : nativeint =
  match !_ffi_handle with
  | Some h -> h
  | None ->
    let h = match !ffi_runtime_so () with
      | Some path when path <> "" -> _ffi_dlopen path
      | _ -> 0n  (* RTLD_DEFAULT *) in
    (* ABI handshake (spec §4.1): a dlopened runtime must report a matching ABI
       version, so a stale/foreign .so is rejected with a clear message rather
       than corrupting at a later call. *)
    if h <> 0n then begin
      let vp = _ffi_dlsym h "march_ffi_abi_version" in
      if vp <> 0n then begin
        let v = Int64.to_int (_ffi_dyncall_i vp [||] 0) in
        if v <> _ffi_abi_expected then
          eval_error "FFI ABI version mismatch: the loaded runtime reports ABI \
                      v%d but this build expects v%d — rebuild the runtime/bindings"
            v _ffi_abi_expected
      end
    end;
    (* Gap 1: load user shim .so if present.  Must happen AFTER the runtime .so
       so that symbols from march_ffi.h (e.g. march_str_borrow) are already in
       the global symbol table when the shim's initialisation code runs. *)
    (match !ffi_shim_so with
     | Some path when path <> "" ->
       (try _ffi_dlopen_extra path
        with Failure msg ->
          eval_error "FFI: could not load user shim .so — %s" msg)
     | _ -> ());
    _ffi_handle := Some h; h

(* =================================================================
   §7  FFI Marshal Layer — see specs/plans/2026-06-22-ffi-interpreter-full.md
   ================================================================= *)

(* Shape descriptor "name:k;…" sorted by field name; must match forge's logic. *)
let ffi_shape_desc (fields : field list) : string =
  let sorted = List.sort (fun a b -> String.compare a.fld_name.txt b.fld_name.txt) fields in
  String.concat "" (List.map (fun f ->
    let k = match f.fld_ty with
      | TyCon ({txt = "Int"|"Bool"|"Unit"|"Atom"; _}, []) -> 'i'
      | TyCon ({txt = "Float"; _}, []) -> 'f'
      | TyVar _ -> 'g'
      | _ -> 'p'
    in
    Printf.sprintf "%s:%c;" f.fld_name.txt k) sorted)

(* Option(Float)/Option(Unit) payloads are boxed (niche would alias None=0). *)
let ffi_payload_is_boxed = function
  | TyCon ({txt = "Float"|"Unit"; _}, []) -> true
  | _ -> false

(* Helper: find index of an item in a list (returns -1 if not found). *)
let list_index pred lst =
  let rec go i = function [] -> -1 | x :: r -> if pred x then i else go (i+1) r
  in go 0 lst

(* Marshal: interpreter value → int64 march_value.
   int_enc=`Raw: Int/Bool as plain machine int (record/variant field slots, top-level).
   int_enc=`Tagged: Int/Bool as tagged word via make_int (Option/Result payloads). *)
let rec ffi_marshal_iv (int_enc : [`Raw | `Tagged]) (ty : ty) (v : value) : int64 =
  match ty, v with
  (* Opaque FFI `resource` handle: pass the raw marshaled bits straight
     through, regardless of the expected type — a VResource is only ever
     produced by ffi_unmarshal_iv's own resource case below, so it's always
     already the correct representation for re-entering an extern call.
     Bump the refcount first: the OCaml [value] keeps its own live reference
     to [mv] independent of this call, but dynamic_ffi_call's post-call
     cleanup unconditionally drops every heap-classified argument it
     marshaled (mirroring the fact that e.g. VString's str_new allocates a
     fresh, call-scoped march_value). A resource is the one case where the
     marshaled march_value is NOT a fresh call-scoped allocation but the same
     long-lived handle the March-level variable still holds, so without this
     dup the cleanup drop would prematurely free it (and run its native
     destructor) after its first use as an argument — e.g. passing the same
     `Db` handle into two successive `sqlite_prepare` calls would close the
     connection after the first. *)
  | _, VResource mv -> Ffi_marshal.dup mv; mv
  | TyCon ({txt = "Int"|"Char"; _}, []), VInt n ->
    let n64 = Int64.of_int n in
    if int_enc = `Tagged then Ffi_marshal.make_int n64 else n64
  | TyCon ({txt = "Bool"; _}, []), VBool b ->
    let n = if b then 1L else 0L in
    if int_enc = `Tagged then Ffi_marshal.make_int n else n
  | TyCon ({txt = "Float"; _}, []), VFloat f ->
    Ffi_marshal.make_float f
  | TyCon ({txt = "Float"; _}, []), VInt n ->
    Ffi_marshal.make_float (Float.of_int n)
  | TyCon ({txt = "Unit"; _}, []), (VUnit | VTuple []) ->
    0L   (* Unit payload inside boxed Some: sentinel 0 *)
  | TyCon ({txt = "String"; _}, []), VString s ->
    Ffi_marshal.str_new s
  | TyCon ({txt = "Bytes"; _}, []), VString s ->
    Ffi_marshal.bytes_new s
  | TyCon ({txt = "Option"; _}, [p_ty]), VCon ("None", []) ->
    if ffi_payload_is_boxed p_ty then Ffi_marshal.none_boxed () else Ffi_marshal.none ()
  | TyCon ({txt = "Option"; _}, [p_ty]), VCon ("Some", [x]) ->
    let pv = ffi_marshal_payload p_ty x in
    if ffi_payload_is_boxed p_ty then Ffi_marshal.some_boxed pv else Ffi_marshal.some pv
  | TyCon ({txt = "Result"; _}, [a_ty; _]), VCon ("Ok", [x]) ->
    Ffi_marshal.ok (ffi_marshal_payload a_ty x)
  | TyCon ({txt = "Result"; _}, [_; e_ty]), VCon ("Err", [x]) ->
    Ffi_marshal.err (ffi_marshal_payload e_ty x)
  | TyCon ({txt = tname; _}, _), VRecord fields ->
    (match Hashtbl.find_opt ffi_type_decl_tbl tname with
     | Some (TDRecord fdecls) ->
       let sorted = List.sort
         (fun a b -> String.compare a.fld_name.txt b.fld_name.txt) fdecls in
       let slots = Array.of_list (List.map (fun fdecl ->
         let v = try List.assoc fdecl.fld_name.txt fields
                 with Not_found ->
                   eval_error "FFI marshal: missing field '%s' in %s" fdecl.fld_name.txt tname in
         ffi_marshal_field fdecl.fld_ty v) sorted) in
       Ffi_marshal.make_record (ffi_shape_desc fdecls) slots
     | _ ->
       eval_error "FFI marshal: %s is not a known record type (use --compile for complex types)" tname)
  | TyCon ({txt = tname; _}, _), VCon (ctor, args) ->
    (match Hashtbl.find_opt ffi_type_decl_tbl tname with
     | Some (TDVariant vars) ->
       let tag = list_index (fun v -> v.var_name.txt = ctor) vars in
       if tag < 0 then eval_error "FFI marshal: unknown constructor %s in %s" ctor tname;
       let var = List.nth vars tag in
       if List.length var.var_args <> List.length args then
         eval_error "FFI marshal: ctor %s arity mismatch" ctor;
       let slots = Array.of_list (List.map2 ffi_marshal_field var.var_args args) in
       Ffi_marshal.make_variant tag slots
     | _ ->
       eval_error "FFI marshal: %s is not a known variant type (use --compile for complex types)" tname)
  | _ ->
    eval_error "FFI marshal: cannot marshal %s across FFI boundary (run with --compile)" (show_ty ty)

and ffi_marshal_field ty v = ffi_marshal_iv `Raw ty v
and ffi_marshal_payload ty v = ffi_marshal_iv `Tagged ty v

(** Does marshalling [v] at type [ty] hand back an *owned* march_value that the
    caller must [drop] after the call?  Mirrors [ffi_marshal_iv]'s allocation
    cases above — keep the two in sync.

    This must be decided from the static type and value shape, never from the
    marshaled bit pattern.  [Int]/[Char]/[Bool] arguments are marshaled `Raw`
    (untagged), so an even value is bit-identical to a heap pointer: reading
    ownership off the bits made every even [Int] argument >= 4096 (the
    runtime's [IS_HEAP_PTR] floor) get decremented as if it were a refcounted
    object.  Chunk sizes and native handles are exactly that shape, so any
    extern doing file I/O crashed while one taking only 0/1 flags survived. *)
and ffi_marshal_owns (ty : ty) (v : value) : bool =
  match ty, v with
  (* Dup'd on the way in (see the VResource case above); the drop balances it. *)
  | _, VResource _ -> true
  | TyCon ({txt = "Int"|"Char"|"Bool"|"Float"|"Unit"; _}, []), _ -> false
  (* Niche Option is the payload's representation, so it inherits its
     ownership; the boxed form always allocates a cell. *)
  | TyCon ({txt = "Option"; _}, [p_ty]), VCon ("None", []) ->
    ffi_payload_is_boxed p_ty
  | TyCon ({txt = "Option"; _}, [p_ty]), VCon ("Some", [x]) ->
    ffi_payload_is_boxed p_ty || ffi_marshal_owns p_ty x
  (* String/Bytes/Result/record/variant all allocate; anything else would have
     raised in ffi_marshal_iv before reaching the drop loop. *)
  | _ -> true

(* Unmarshal: int64 march_value → interpreter value. *)
let rec ffi_unmarshal_iv (int_enc : [`Raw | `Tagged]) (ty : ty) (mv : int64) : value =
  match ty with
  | TyCon ({txt = "Int"|"Char"; _}, []) ->
    VInt (Int64.to_int (if int_enc = `Tagged then Ffi_marshal.get_int mv else mv))
  | TyCon ({txt = "Bool"; _}, []) ->
    VBool ((if int_enc = `Tagged then Ffi_marshal.get_int mv else mv) <> 0L)
  | TyCon ({txt = "Float"; _}, []) ->
    VFloat (Ffi_marshal.get_float mv)
  | TyCon ({txt = "Unit"; _}, []) ->
    VUnit
  | TyCon ({txt = "String"; _}, []) ->
    VString (Ffi_marshal.str_borrow_copy mv)
  | TyCon ({txt = "Bytes"; _}, []) ->
    VString (Ffi_marshal.bytes_borrow_copy mv)
  | TyCon ({txt = "Option"; _}, [p_ty]) ->
    if ffi_payload_is_boxed p_ty then begin
      (* None_boxed = tag 0, Some_boxed = tag 1 *)
      if Ffi_marshal.variant_tag mv = 0 then VCon ("None", [])
      else VCon ("Some", [ffi_unmarshal_payload p_ty (Ffi_marshal.variant_field mv 0)])
    end else begin
      if mv = 0L then VCon ("None", [])
      else VCon ("Some", [ffi_unmarshal_payload p_ty mv])  (* niche: Some value = the payload *)
    end
  | TyCon ({txt = "Result"; _}, [a_ty; e_ty]) ->
    if Ffi_marshal.variant_tag mv = 0
    then VCon ("Ok",  [ffi_unmarshal_payload a_ty (Ffi_marshal.variant_field mv 0)])
    else VCon ("Err", [ffi_unmarshal_payload e_ty (Ffi_marshal.variant_field mv 0)])
  | TyCon ({txt = tname; _}, _) when Hashtbl.mem ffi_resource_tbl tname ->
    (* `resource Foo` — an opaque FFI handle (see ffi_resource_tbl comment).
       Never consult ffi_type_decl_tbl's variant path for these: the raw bits
       are not a variant discriminant, just wrap them as-is. *)
    VResource mv
  | TyCon ({txt = tname; _}, _) ->
    (match Hashtbl.find_opt ffi_type_decl_tbl tname with
     | Some (TDRecord fdecls) ->
       let sorted = List.sort
         (fun a b -> String.compare a.fld_name.txt b.fld_name.txt) fdecls in
       let fields = List.mapi (fun i fdecl ->
         (fdecl.fld_name.txt, ffi_unmarshal_field fdecl.fld_ty (Ffi_marshal.record_field mv i)))
         sorted in
       VRecord fields
     | Some (TDVariant vars) ->
       let tag = Ffi_marshal.variant_tag mv in
       let var = (try List.nth vars tag
                  with Failure _ | Invalid_argument _ ->
                    eval_error "FFI unmarshal: variant tag %d out of range for %s" tag tname) in
       let args = List.mapi (fun i arg_ty ->
         ffi_unmarshal_field arg_ty (Ffi_marshal.variant_field mv i))
         var.var_args in
       VCon (var.var_name.txt, args)
     | _ ->
       eval_error "FFI unmarshal: unknown type %s (run with --compile)" tname)
  | _ ->
    eval_error "FFI unmarshal: cannot unmarshal %s from FFI boundary (run with --compile)" (show_ty ty)

and ffi_unmarshal_field ty mv = ffi_unmarshal_iv `Raw ty mv
and ffi_unmarshal_payload ty mv = ffi_unmarshal_iv `Tagged ty mv

(** Dynamically call an extern.  Returns None if the binding uses unsupported
    types (upcalls/closures); otherwise calls the function and returns the
    result as a March [value]. *)
let dynamic_ffi_call (lib : string) (sym : string)
    (param_tys : ty list) (ret_ty : ty) (ef_raises : bool)
    (args : value list) : value option =
  (* Load the runtime .so first — marshal calls lazy-init from RTLD_DEFAULT,
     which only works once the .so is loaded with RTLD_GLOBAL. *)
  let h = _ffi_get_handle () in
  Ffi_marshal.reset ();   (* invalidate pointer cache if a new .so was just loaded *)
  (* Classify each arg as GP (int64) or FP (float) based on its static type. *)
  (* [`GP (word, owned)] — [owned] records whether marshalling allocated a
     reference we must drop after the call.  It is computed from the static
     type, not from [word]'s bits: see [ffi_marshal_owns]. *)
  let classify_arg ty v : [`GP of int64 * bool | `FP of float | `Err] =
    match ty with
    | TyCon ({txt = "Float"; _}, []) ->
      (match v with VFloat f -> `FP f | VInt n -> `FP (Float.of_int n) | _ -> `Err)
    | TyArrow _ ->
      (* Gap 2: closures/upcalls as FFI arguments require --compile.
         The interpreter cannot synthesize a C function pointer for an OCaml
         closure without a JIT trampoline.  Return `Err` so dynamic_ffi_call
         returns None and the caller emits a clear diagnostic.
         Future work: allocate mmap'd trampolines or use libffi to create real
         C function pointers here, enabling interpreter upcalls. *)
      `Err
    | _ ->
      (try `GP (ffi_marshal_field ty v, ffi_marshal_owns ty v)
       with Eval_error _ -> `Err)
  in
  let classified = List.map2 classify_arg param_tys args in
  if List.exists (fun c -> c = `Err) classified then None
  else begin
    (* Look up symbol first in the runtime handle, then fall back to the global
       symbol scope (RTLD_DEFAULT = 0n).  The fallback finds symbols from any
       RTLD_GLOBAL-loaded library, including user shim .so files loaded by
       _ffi_dlopen_extra (Gap 1). *)
    let fnptr =
      let p = _ffi_dlsym h sym in
      if p <> 0n then p else _ffi_dlsym 0n sym
    in
    if fnptr = 0n then
      eval_error "extern %s:%s — symbol not found for interpreter FFI \
                  (build the runtime, or run with --compile)" lib sym;
    (* Optionally prepend a raises-env pointer as the first GP arg. *)
    let env_ptr = if ef_raises then Some (Ffi_marshal.alloc_env ()) else None in
    let gp_prefix = match env_ptr with
      | Some p -> [Ffi_marshal.env_ptr_i64 p] | None -> [] in
    let gp_args = Array.of_list (gp_prefix @
      List.filter_map (function `GP (i, _) -> Some i | _ -> None) classified) in
    let fp_args = Array.of_list (
      List.filter_map (function `FP f -> Some f | _ -> None) classified) in
    let ni = Array.length gp_args in
    let nf = Array.length fp_args in
    (* Determine the actual C return type:
       - `raises fn f(...): Result(Float,E)` → C returns double (bare Ok payload)
       - `fn f(...): Float`                  → C returns double
       - everything else                     → C returns int64_t *)
    let c_ret_is_float = match ret_ty with
      | TyCon ({txt = "Float"; _}, []) -> true
      | TyCon ({txt = "Result"; _}, [TyCon ({txt = "Float"; _}, []); _]) when ef_raises -> true
      | _ -> false
    in
    let result =
      if c_ret_is_float then begin
        let f = if nf = 0 then _ffi_dyncall_d fnptr gp_args ni
                else _ffi_dyncall_fd fnptr gp_args ni fp_args nf in
        (match env_ptr with
         | None -> Some (VFloat f)
         | Some p ->
           let v = if Ffi_marshal.env_raised p then
             let e_ty = (match ret_ty with TyCon({txt="Result";_},[_;e]) -> e | _ -> ret_ty) in
             let ev = ffi_unmarshal_payload e_ty (Ffi_marshal.env_err p) in
             VCon ("Err", [ev])
           else VCon ("Ok", [VFloat f]) in
           Ffi_marshal.free_env p;
           Some v)
      end else begin
        let raw = if nf = 0 then _ffi_dyncall_i fnptr gp_args ni
                  else _ffi_dyncall_fi fnptr gp_args ni fp_args nf in
        (* An Int is 63 bits: a C int64_t outside [-2^62, 2^62) has no March
           value, and Int64.to_int would silently wrap it.  Panic instead,
           with the compiled wrapper's text (Llvm_toplevel.ffi_int_shim). *)
        let check_int ty =
          match ty with
          | TyCon ({txt = "Int"; _}, [])
            when Int64.compare raw (Int64.of_int min_int) < 0
                 || Int64.compare raw (Int64.of_int max_int) > 0 ->
            eval_error "extern `%s` returned %Ld, outside Int's range" sym raw
          | _ -> ()
        in
        let v =
          match env_ptr with
          | None -> check_int ret_ty; ffi_unmarshal_field ret_ty raw
          | Some p ->
            let v = if Ffi_marshal.env_raised p then
              let e_ty = (match ret_ty with TyCon({txt="Result";_},[_;e]) -> e | _ -> ret_ty) in
              let ev = ffi_unmarshal_payload e_ty (Ffi_marshal.env_err p) in
              VCon ("Err", [ev])
            else
              let ok_ty = (match ret_ty with TyCon({txt="Result";_},[a;_]) -> a | _ -> ret_ty) in
              check_int ok_ty;
              VCon ("Ok", [ffi_unmarshal_field ok_ty raw]) in
            Ffi_marshal.free_env p;
            v
        in
        Some v
      end
    in
    (* Drop only the references marshalling actually allocated.  The [is_heap]
       check stays as a defensive second gate, but [owned] is what makes this
       correct — an unowned scalar can look heap-shaped. *)
    List.iter (function
      | `GP (i, true) when Ffi_marshal.is_heap i -> Ffi_marshal.drop i
      | _ -> ()) classified;
    result
  end















(* [base_env] moved to eval_builtins.ml.  Re-exported here because
   [Eval.base_env] has external call sites across the compiler and the
   test suite. *)
let base_env = Eval_builtins.base_env

(* =================================================================
   §8  Evaluation
   ================================================================= *)

(* ── Global-tail lookup cache ─────────────────────────────────────────
   [env] is a cons list whose suffix (builtins + loaded module fns) is
   physically shared by every closure and call frame. Scanning it per
   variable reference was 95% of interpreted run time. We remember that
   suffix pointer and hash its contents; [lookup] scans only the local
   prefix (typically < 20 entries) and then probes the table.
   Invariants:
   - a name's value in the table is the FIRST occurrence in the tail
     (same as the scan), built by inserting from the end;
   - [global_tail] is compared with physical equality ([==]); an env that
     does not share the pointer is scanned to the end exactly as before. *)
let global_tail : env ref = ref []
let global_tbl : (string, value) Hashtbl.t = Hashtbl.create 1024

(* Secondary tails, same contract as [global_tail]: the final environment of
   each EARLIER source-file scope of the top-level module (in practice
   prelude.march's), which [eval_module_env] closes that file's own
   functions over instead of the program-wide environment — see
   [top_level_file_runs]. Without a table here every prelude-function call
   would scan its whole ~650-entry tail linearly. *)
let scope_tails : (env * (string, value) Hashtbl.t) list ref = ref []

let tbl_of_env (tail : env) : (string, value) Hashtbl.t =
  let tbl = Hashtbl.create 1024 in
  List.iter (fun (k, v) -> Hashtbl.replace tbl k v) (List.rev tail);
  tbl

let install_global_tail (tail : env) : unit =
  global_tail := tail;
  Hashtbl.reset global_tbl;
  List.iter (fun (k, v) -> Hashtbl.replace global_tbl k v) (List.rev tail)

let install_scope_tails (tails : env list) : unit =
  scope_tails := List.map (fun t -> (t, tbl_of_env t)) tails

let clear_global_tail () : unit =
  global_tail := [];
  Hashtbl.reset global_tbl;
  scope_tails := []

let rec find_scope_tbl (env : env) = function
  | [] -> None
  | (t, tbl) :: rest -> if t == env then Some tbl else find_scope_tbl env rest

(** Monomorphic assoc over [env]. [List.assoc_opt] goes through polymorphic
    [compare] (caml_compare → compare_val → memcmp per entry); on a ~650-entry
    builtin tail that was ~95% of interpreted run time (sampled 2026-08-23). *)
let rec assoc_str (name : string) (env : env) : value option =
  if env == !global_tail && env != [] then Hashtbl.find_opt global_tbl name
  else
  match env with
  | [] -> None
  | (k, v) :: rest ->
    if String.equal k name then Some v
    else
      match !scope_tails with
      | [] -> assoc_str name rest
      | tails ->
        (match find_scope_tbl env tails with
         | Some tbl -> Hashtbl.find_opt tbl name
         | None -> assoc_str name rest)

let lookup name env =
  match assoc_str name env with
  | Some v -> v
  | None ->
    (* Qualified module references (dotted names like "Beta.value") are desugared
       from EField to EVar by the desugar pass.  If not found in the lexical env,
       check the global module_registry so that cross-module calls work regardless
       of load order — a closure captured in Alpha can call Beta.value even if
       Beta was evaluated after Alpha. *)
    if String.contains name '.' then
      (* `Cst.make` written (or qualified by the desugarer) inside module
         `Cst` while `Cst` is still being initialised: a module-level `let`
         that calls a sibling.  The module's qualified names are registered
         only when its body finishes, but the sibling is already bound bare
         in [env].  Tried last, after every registry lookup. *)
      let own_module_lookup () =
        let path = List.rev !module_stack in
        let rec suffixes = function [] -> [] | _ :: tl as l -> l :: suffixes tl in
        let hit =
          List.find_map (fun parts ->
              let pre = String.concat "." parts ^ "." in
              let pl = String.length pre in
              if String.length name > pl && String.sub name 0 pl = pre then
                let rest = String.sub name pl (String.length name - pl) in
                if String.contains rest '.' then None else assoc_str rest env
              else None)
            (suffixes path)
        in
        match hit with
        | Some v -> v
        | None -> eval_error "unbound variable: %s" name
      in
      (match Hashtbl.find_opt module_registry name with
       | Some v -> v
       | None ->
         (* Try loading the module on demand from stdlib *)
         let dot = String.index name '.' in
         let mod_name = String.sub name 0 dot in
         ensure_module_loaded mod_name;
         (match Hashtbl.find_opt module_registry name with
          | Some v -> v
          | None ->
            (* Interface dispatch fallback: progressively strip leading module
               components to resolve "Conduit.Storage.checkpoint_get" →
               "Storage.checkpoint_get" which is registered in module_registry
               when the impl was evaluated. *)
            let rec strip_lookup nm =
              match String.index_opt nm '.' with
              | None -> own_module_lookup ()
              | Some i ->
                let shorter = String.sub nm (i+1) (String.length nm - i - 1) in
                match Hashtbl.find_opt module_registry shorter with
                | Some v -> v
                | None -> strip_lookup shorter
            in
            strip_lookup name))
    else
      eval_error "unbound variable: %s" name

(** The type-dispatcher of method [mname] of the general interface [iface]:
    calls the impl for the runtime type of the first argument. *)
let dispatcher_of (iface : string) (mname : string) : value =
  VBuiltin ("$dispatch$" ^ iface ^ "$" ^ mname, fun args ->
      match args with
      | arg0 :: _ ->
        (match dispatch_type_name_of_value arg0 with
         | Some tname ->
           (match Hashtbl.find_opt iface_method_tbl (iface, mname, tname) with
            | Some m -> !iface_dispatch_hook m args
            | None -> eval_error
                "no implementation of interface `%s` for type `%s`" iface tname)
         | None -> eval_error
             "cannot dispatch interface method `%s`: argument has no dispatchable type" mname)
      | [] -> eval_error
          "interface method `%s` called with no arguments" mname)

(** Extract parameter names from a single fn_clause (after desugaring,
    all params are FPNamed or FPPat(PatVar)). *)
let clause_params (clause : fn_clause) : string list =
  List.map (function
      | FPNamed p       -> p.param_name.txt
      | FPPat (PatVar n) -> n.txt
      | FPPat _         -> eval_error "unexpected pattern param after desugaring"
      | FPDefault (p, _) -> p.param_name.txt  (* desugar should have expanded these *)
    ) clause.fc_params

(** Extract span from an expression, or dummy_span if unavailable. *)
let span_of_expr (e : expr) : span =
  match e with
  | ELit (_, sp) | EApp (_, _, sp) | ECon (_, _, sp)
  | ELam (_, _, sp) | EBlock (_, sp) | ELet (_, sp)
  | EMatch (_, _, sp) | ETuple (_, sp) | ERecord (_, sp)
  | ERecordUpdate (_, _, sp) | EField (_, _, sp)
  | EIf (_, _, _, sp) | ERestrict (_, _, sp) | EMock (_, _, _, sp) | ECond (_, sp) | EPipe (_, _, sp) | EAnnot (_, _, sp)
  | EHole (_, sp) | EAtom (_, _, sp) | ESend (_, _, sp)
  | ESpawn (_, sp) | EDbg (_, sp) | ELetFn (_, _, _, _, sp) -> sp
  | ELetQ (_, _, _, sp) | ELetStar (_, _, _, sp) -> sp
  | EAssert (_, sp) -> sp
  | ESigil (_, _, sp) -> sp
  | ERefineMsg (_, _, sp) -> sp
  | EProof (_, sp) -> sp
  | EVar n -> n.span
  | EResultRef _ -> dummy_span

(** Evaluate a block: return the value of the last expression.
    [ELet] bindings extend the environment for subsequent expressions.

    This is the operational semantics of Core March's block rules — see
    `specs/lang/core-march.md` §4.2 (E-Blk-Last, E-Blk-Let, E-LetFn,
    E-Blk-Seq). Each arm below is annotated with the spec rule it implements. *)
let rec eval_block (env : env) (es : expr list) : value =
  match es with
  | []      -> VUnit
  | [e]     -> eval_expr env e  (* E-Blk-Last — core-march.md §4.2 *)
  | ELet (b, _) :: rest ->      (* E-Blk-Let — core-march.md §4.2 *)
    let v = eval_expr env b.bind_expr in
    let bindings = match match_pattern v b.bind_pat with
      | Some bs -> bs
      | None    -> raise (Match_failure
                            (Printf.sprintf "let binding pattern failed: the value %s did not match the expected pattern"
                               (value_to_string v)))
    in
    eval_block (bindings @ env) rest
  (* Local named recursive function: fn go(params) do body end *)
  | ELetFn (name, params, _, body, _) :: rest ->
    (* E-LetFn — core-march.md §4.2 — env_ref recursive knot: the closure's
       body reads !env_ref at call time (deferred), and env_ref is
       back-patched to env' (which contains name -> rec_v) below, so the
       closure's own name resolves to itself once called. *)
    let param_names = List.map (fun p -> p.param_name.txt) params in
    (* Use the env_ref trick so the function can call itself recursively. *)
    let env_ref = ref env in
    (* Captured NOW (this ELetFn's own construction point), not inside the
       `fun args -> …` below — see [VClosure]'s doc comment. *)
    let defn_prefix = effective_module_prefix () in
    let cap = current_capture () in
    let rec_v = VBuiltin ("<rec:" ^ name.txt ^ ">", fun args ->
      let call_env = !env_ref in
      apply (VClosure (call_env, param_names, body, defn_prefix, cap)) args) in
    let env' = (name.txt, rec_v) :: env in
    env_ref := env';
    eval_block env' rest
  | e :: rest ->  (* E-Blk-Seq — core-march.md §4.2 *)
    let _ = eval_expr env e in
    eval_block env rest

(** Apply a callable value to a list of argument values. *)
and apply_inner (fn_val : value) (args : value list) : value =
  match fn_val with
  | VClosure (closure_env, params, body, defn_prefix, cap) ->
    (* The type [() -> R] covers [fn _ -> e] as well as [fn -> e], so a
       well-typed [f()] can reach a one-parameter closure.  Its parameter is
       unit, as in compiled code ([Llvm_emit_call.unit_arg]). *)
    let args = match params, args with [ _ ], [] -> [ VUnit ] | _ -> args in
    if List.length params <> List.length args then
      eval_error "arity mismatch: expected %d args, got %d"
        (List.length params) (List.length args);
    let env' = List.combine params args @ closure_env in
    (* The authority the closure was made under, around its body; [None]
       runs under the caller's ([VClosure]'s doc comment).  Allocates (the
       [Some]) only when it swaps: nothing for [None] or for an authority
       physically already in force.  Computed before any other state below
       is written: entering a grant frame calls March code, and if that
       raised, nothing would be left to restore. *)
    let saved_cap =
      match cap with
      | Some (VCon (t, [ layer; enter ])) when t == grant_tag ->
        (* A grant frame (ocap phase 6, [grant_tag]): the caller's authority
           intersected with the grant, entered as [enter_grant_around]
           does. *)
        if layer_in_force layer then None else Some (apply enter [ layer ])
      | Some a when a != !Eval_builtins.cap_slot ->
        let s = !Eval_builtins.cap_slot in
        Eval_builtins.cap_slot := a;
        Some s
      | _ -> None
    in
    (* Install this closure's own captured lexical prefix as the ambient
       [closure_prefix_override] for the duration of its body — see
       [VClosure]'s and [effective_module_prefix]'s doc comments.
       Exception-safe (Fun.protect) so a raised exception (Match_failure,
       March panic, …) never leaves a stale override in place for whatever
       runs next (a supervisor restart, a sibling actor handler, …).
       Unconditional (no fast path for [defn_prefix = ""]) even though that
       is the overwhelmingly common case: [module_stack] can be transiently
       non-empty here too (on-demand stdlib loading via [module_loader] can
       recurse into [eval_decl] while a closure body is mid-evaluation), so
       skipping the override write would let a STALE [current_doc_prefix]
       leak through instead of this closure's own (correctly empty)
       declaring prefix. Correctness over the small constant-factor cost on
       this hot path. *)
    let saved = !closure_prefix_override in
    closure_prefix_override := Some defn_prefix;
    (* A function body is not module-initialiser code, even when a module
       let's initialiser called it ([module_init]). *)
    let saved_init = !module_init in
    if saved_init then module_init := false;
    (* The capture oracle (test instrumentation; [None] normally). *)
    let tracked =
      match !Eval_prim.capture_oracle with Some o -> o.co_enter (span_of_expr body) | None -> false
    in
    (* [call_return_hook] is a no-op natively; in the browser REPL it is the
       stack bounce on the return path (see [Eval_prim.call_return_hook]).
       It runs in [~finally] so an exception unwinding a deep recursion (a
       March panic 20000 calls down) is bounced too, not only a normal
       return. *)
    Fun.protect
      ~finally:(fun () ->
          closure_prefix_override := saved;
          if saved_init then module_init := true;
          (match saved_cap with Some s -> Eval_builtins.cap_slot := s | None -> ());
          (if tracked then match !Eval_prim.capture_oracle with Some o -> o.co_leave () | None -> ());
          !call_return_hook ())
      (fun () -> eval_expr env' body)

  | VBuiltin (name, f) ->
    (match !Eval_prim.reduction_guard with Some check -> check name args | None -> ());
    (* Witness-validation effect guard — see [Eval_prim.builtin_guard]. *)
    (match !Eval_prim.builtin_guard with
     | Some g -> g name
     | None -> ());
    (* Ocap phase 7: in a test build, once a `mock` has been entered, an
       interceptable operation consults the mocks in force ([mock_call]). *)
    (match !Eval_runtime.mock_fns with
     | None -> f args
     | Some fns ->
       (match Hashtbl.find_opt Eval_runtime.mock_ops name with
        | None -> f args
        | Some op -> mock_call fns op name f args))

  | VForeign (lib, sym, ef_raises, param_tys, ret_ty) ->
    if Option.is_some !Eval_prim.reduction_guard then raise (Eval_prim.Blocked_builtin sym);
    (match !foreign_guard_fn with
     | Some g -> ignore (apply g [])
     | None -> ());
    (* 1. Static OCaml stub (libm/libc math etc.). Keyed by both the C symbol
          and the bare extern name so `= "sym"` and default bindings both hit. *)
    (match Hashtbl.find_opt foreign_stubs (lib, sym) with
     | Some f -> f args
     | None ->
       (* 2. Dynamic call via marshal layer (dlopen + typed trampoline). *)
       (match dynamic_ffi_call lib sym param_tys ret_ty ef_raises args with
        | Some v -> v
        | None ->
          eval_error "extern %s:%s — interpreter FFI cannot marshal the argument \
                      or return types of this binding (closures/upcalls not yet \
                      supported). Run with --compile." lib sym))

  | VMultiarity variants ->
    let n = List.length args in
    (match List.assoc_opt n variants with
     | Some fn_v -> apply fn_v args
     | None ->
       let arities = List.map (fun (a, _) -> string_of_int a) variants in
       eval_error "arity mismatch: function accepts %s args, got %d"
         (String.concat " or " arities) n)

  | _ -> eval_error "applied non-function value: %s" (value_to_string fn_val)

(** An interceptable operation [name] (real implementation [f]) under the
    interpreter's twin of the test build's dispatch wrapper
    ([Io_ops_gen.dispatch_wrapper]): the innermost mock covering it
    ([Authority.mock_for]) gets it when its handler has the field; a handler
    without it runs the real operation, checked against the authority outside
    the mock ([Authority.mock_fallthrough]); no mock runs it as is.  An
    absent field (a partial record literal) reads as [None]. *)
and mock_call ((mock_for, fallthrough) : value * value) (op : Eval_runtime.mock_op)
    (name : string) (f : value list -> value) (args : value list) : value =
  let arg i = match List.nth_opt args i with Some v -> v | None -> VUnit in
  let target =
    match op.Eval_runtime.mo_target with
    | March_caps.Mock_target.Lit s -> s
    | March_caps.Mock_target.Arg i -> (match arg i with VString s -> s | _ -> "")
    | March_caps.Mock_target.Int_arg i -> (match arg i with VInt n -> string_of_int n | _ -> "")
    | March_caps.Mock_target.Host_port (i, j) ->
      (match arg i, arg j with VString h, VInt p -> h ^ ":" ^ string_of_int p | _ -> "")
  in
  let kind = VString op.Eval_runtime.mo_kind in
  match apply mock_for [ kind; VString target ] with
  | VCon ("Some", [ VInt id ]) ->
    let field =
      match Eval_runtime.mock_lookup id with
      | VRecord fields -> List.assoc_opt name fields
      | _ -> None
    in
    (match field, op.Eval_runtime.mo_shape with
     | Some (VCon ("Some", [ v ])), Eval_runtime.Mock_value -> v
     | Some (VCon ("Some", [ g ])), Eval_runtime.Mock_unit -> apply g [ VUnit ]
     | Some (VCon ("Some", [ g ])), Eval_runtime.Mock_args -> apply g args
     | _ ->
       ignore (apply fallthrough [ kind; VString target ]);
       f args)
  | _ -> f args

(** Depth-tracking wrapper around [apply_inner]. *)
and apply (fn_val : value) (args : value list) : value =
  (match !debug_ctx with
   | Some ctx -> ctx.dc_depth <- ctx.dc_depth + 1
   | None -> ());
  let result =
    (try `Ok (apply_inner fn_val args)
     with exn -> `Err exn)
  in
  (match !debug_ctx with
   | Some ctx -> ctx.dc_depth <- max 0 (ctx.dc_depth - 1)
   | None -> ());
  match result with
  | `Ok v    -> v
  | `Err exn -> raise exn

(** Main expression evaluator (inner, no tracing).

    This is the operational semantics of Core March — see
    `specs/lang/core-march.md` §4. Each core-construct arm below is annotated
    with the spec rule it implements. *)
and eval_expr_inner (env : env) (e : expr) : value =
  (match !Eval_prim.reduction_guard with
   | None -> ()
   | Some _ ->
     match e with
     | EApp (EVar { txt = ("self" | "Node.send" | "Node.enqueue" | "Node.accepts" | "Node.accepts_tag"
                          | "Node.schema_matches" | "Node.schema_of"); _ }, _, _) ->
       raise (Eval_prim.Blocked_builtin "node operation")
     | ECon (n, _, _) when March_caps.Scope_expr.is_cap_path n.txt ->
       raise (Eval_prim.Blocked_builtin "capability")
     | ELit _ | EVar _ | EApp _ | ECon _ | ELam _ | EBlock _ | ELet _ | EMatch _ | ETuple _
     | ERecord _ | ERecordUpdate _ | EField _ | EIf _ | ECond _ | EAnnot _ | EAtom _
     | ELetFn _ | ELetQ _ -> ()
     | _ -> raise (Eval_prim.Blocked_builtin "non-computational expression"));
  match e with
  | ELit (LitInt n, _)    -> VInt n     (* E-Lit — core-march.md §4.2 *)
  | ELit (LitFloat f, _)  -> VFloat f   (* E-Lit — core-march.md §4.2 *)
  | ELit (LitString s, _) -> VString s  (* E-Lit — core-march.md §4.2 *)
  | ELit (LitBool b, _)   -> VBool b    (* E-Lit — core-march.md §4.2 *)
  | ELit (LitAtom a, _)   -> VAtom a    (* E-Lit — core-march.md §4.2 *)

  | EVar n ->  (* E-Var — core-march.md §4.2 *)
    let v = lookup n.txt env in
    if !callee_var then (callee_var := false; edge_read env n.span v v)
    else (match v with
        | VBuiltin _ -> (
          (* A nested grant's frame is entered inside the captured
             authority, as the compiled edge wrapper is the value the
             capture closes over. *)
          let v' = capture_named_value n.txt (edge_read env n.span v v) in
          (* The capture oracle: a named function read as a value is a
             function value from here on. *)
          match !Eval_prim.capture_oracle, v' with
          | Some o, VBuiltin (bname, f) ->
            VBuiltin
              ( bname,
                fun args ->
                  if o.co_enter n.span then Fun.protect ~finally:o.co_leave (fun () -> f args) else f args )
          | _ -> v')
        | VMultiarity _ | VClosure _ -> edge_read env n.span v v
        | _ -> v)

  | EHole (name, _) ->
    let label = match name with Some n -> "?" ^ n.txt | None -> "?" in
    eval_error "typed hole `%s` reached the evaluator — the type checker should have caught this" label

  | EApp _ when March_ast.Vault_dispatch.rewrite e <> None ->
    eval_expr env (Option.get (March_ast.Vault_dispatch.rewrite e))

  | EApp (EVar ({ txt = "self"; _ } as n), [], _)
    when (match List.assoc_opt "self" env with Some (VPid _) -> true | _ -> false) ->
    (* `self()` inside an actor handler, where `self` is bound to this actor's
       pid (see [run_scheduler]).  The typechecker accepts both spellings as
       the same Pid (a zero-arg call of a value is the value), and the call
       form is the one the Phase 4 actor tests and older code use; without
       this arm it would apply a pid.  Outside a handler `self` is the
       builtin, not a VPid, and the ordinary call below reaches it. *)
    lookup n.txt env

  (* The typed remote send (stdlib/node.march).  Encode with the derived
     `JsonTo` impl taken straight out of [impl_tbl] (the bare `to_json`
     binding is the LAST derive's, as the `from_json` note below explains)
     and call the explicit form.

     The type comes from the typechecker's per-site record when there is one
     (March_ast.Json_dispatch, the same tag the compiled rewrite puts on the
     wire, module-qualified), and otherwise from the VALUE -- the interpreter
     runs unchecked programs too (the stdlib March test harness parses,
     desugars and evaluates, and never typechecks), and a message in hand
     names its own type the way the generic `to_json` builtin resolves it
     ([type_name_of_value]: a record's registered shape, a constructor's
     parent type).  On that path the tag is the runtime (short) name.  Only a
     value no table and no shape can name reaches the panicking body. *)
  | EApp (EVar { txt = ("Node.accepts" | "Node.accepts_tag" | "Node.schema_matches" | "Node.schema_of"); _ }, _, sp)
    when March_ast.Json_dispatch.find sp <> None ->
    (* `@[remote]`'s tag test (Desugar_remote): the typechecker minted the tag
       from the witness's parameter type; compare the delivery's tag with it.
       Unchecked runs have no table and reach `Node.accepts`'s panicking body. *)
    (match March_ast.Json_dispatch.node_send_rewrite e with
     | Some e' -> eval_expr env e'
     | None -> assert false)
  | EApp (EVar { txt = ("Node.send" | "Node.enqueue") as callee; span = fsp } as f, args, sp)
    when March_ast.Json_dispatch.tagged_callee callee (List.length args) <> None ->
    (* `Node.enqueue(q, to, msg, policy)` is the same send through a NodeQueue:
       the message is the third argument of both, and the tagged form keeps
       any trailing arguments.  Each argument is evaluated exactly once, in
       order, before the type is resolved -- a guard that peeked at the
       message would evaluate it twice. *)
    let vals = List.map (eval_expr env) args in
    let tagged = Option.get (March_ast.Json_dispatch.tagged_callee callee (List.length args)) in
    (match vals with
     | dst :: to_ :: msg :: rest ->
       let tag =
         match March_ast.Json_dispatch.find sp with
         | Some t -> Some t
         | None -> type_name_of_value msg
       in
       (match tag with
        | None ->
          (* Neither the table nor the value names the type: the ordinary
             call, i.e. the callee's own body, which panics saying so. *)
          apply (eval_expr env f) vals
        | Some tag ->
          let codec =
            match Hashtbl.find_opt impl_tbl ("JsonTo", March_ast.Json_dispatch.short tag) with
            | Some c -> c
            | None ->
              eval_error "%s: no derived Json encoder registered for `%s`" callee tag
          in
          let json = apply codec [msg] in
          let send = eval_expr env (EVar { txt = tagged; span = fsp }) in
          (* The schema hash (build step 9): the typechecker's, or none on an
             unchecked run -- a receiver then compares the tag alone. *)
          apply send ([dst; to_; VString tag; VString (March_ast.Json_dispatch.find_schema sp); json] @ rest))
     | _ -> assert false)

  (* `a && b` / `a || b` short-circuit: [b] is evaluated only when [a] does
     not already decide the result (E-And / E-Or, core-march.md §4.4.1).  The
     parser builds both as an ordinary [EApp] of the builtin, and no program
     can rebind the operator symbols, so the name alone identifies them.
     TIR lowering does the same (lower_expr.ml). *)
  | EApp (EVar { txt = "+"; _ }, [ a; b ], _)
    when (* cheap pre-check: a literal scope [+] has a cap-path ECon, [()] or
            a [+] node on BOTH sides; a plain [x + 1] costs only these tests *)
      (let maybe_scope = function
         | ECon (n, _, _) -> March_caps.Scope_expr.is_cap_path n.txt
         | ETuple ([], _) -> true
         | EApp (EVar { txt = "+"; _ }, [ _; _ ], _) -> true
         | _ -> false in
       maybe_scope a && maybe_scope b)
      && (match March_caps.Scope_expr.classify e with
      | March_caps.Scope_expr.Literal _ -> true | _ -> false) ->
    (* a [+] chain of literal scope entries folds to one literal *)
    ensure_module_loaded "Scope";
    (match March_caps.Scope_expr.classify e with
     | March_caps.Scope_expr.Literal entries ->
       let text = match March_ast.Cap_request.request_of_entries entries with
         | "", _ -> "()" | t, _ -> t in
       apply (lookup "Scope.literal" env) [ VString text ]
     | _ -> assert false)

  | EApp (EVar { txt = ("&&" | "||") as op; _ }, [a; b], _) ->
    (match op, eval_expr env a with
     | "&&", VBool false -> VBool false
     | "||", VBool true -> VBool true
     | _, VBool _ ->
       (match eval_expr env b with
        | VBool _ as v -> v
        | _ -> eval_error "%s: right operand must be a boolean" op)
     | _ -> eval_error "%s: left operand must be a boolean" op)

  | EApp (f, args, sp) ->
    (* E-App-Clo / E-App-Prim — core-march.md §4.2 (dispatch on fn_val's shape
       happens inside apply/apply_inner: VClosure -> E-App-Clo, VBuiltin -> E-App-Prim) *)
    check_reductions ();
    let fn_name = match f with
      | EVar n -> n.txt
      | EField (_, field, _) -> field.txt
      | _ -> "<anon>"
    in
    (if !March_coverage.Coverage.coverage_enabled then
      March_coverage.Coverage.record_fn_call fn_name);
    (* `from_json` dispatches on its RESULT type, which no value in hand can
       reveal, so `derive Json` binds the bare name in the environment and the
       LAST type to derive Json in a module owned it — every earlier type's
       decode silently ran the wrong decoder and returned a DecodeError that
       looked like bad input.  The typechecker resolves the target per call
       site (March_ast.Json_dispatch, written by the capability sweep in
       Typecheck_caps); when it did, take the impl straight out of [impl_tbl]
       instead of the shadowed name.

       Falls through to the ordinary lookup when the site is unresolved (the
       result type was never pinned) or when no impl is registered for the
       resolved type — the previous behaviour, not an error, because a
       resolved-but-absent impl is a program the typechecker already rejected
       or a shape this does not model. *)
    let json_iface_of = function
      | "from_json" -> Some "JsonFrom"
      | "from_json_events" -> Some "JsonFromEvents"
      | _ -> None
    in
    let dispatched =
      match f with
      | EVar n ->
        (match json_iface_of n.txt with
         | None -> None
         | Some iface ->
           (match March_ast.Json_dispatch.find sp with
            | None -> None
            | Some tname -> Hashtbl.find_opt impl_tbl (iface, tname)))
      | _ -> None
    in
    let fn_val = match dispatched with
      | Some v -> v
      | None ->
        (match f with
         | EVar _ ->
           (* The [EVar] arm clears the flag as it reads it; an exception on
              the way (an unbound name) must not leave it set.  No closure:
              this is the interpreter's hottest path. *)
           callee_var := true;
           (match eval_expr env f with
            | v -> v
            | exception e -> callee_var := false; raise e)
         | _ -> eval_expr env f)
    in
    let arg_vals = List.map (eval_expr env) args in
    march_stack_push fn_name sp;
    (* Leave March-panic frames live for the backtrace handler.
       Pop for all other exceptions (Yield, Stack_overflow, etc.) so they
       don't corrupt subsequent backtraces. *)
    (match apply fn_val arg_vals with
     | v -> march_stack_pop (); v
     | exception (Eval_error _ | Match_failure _ | Assert_failure _ as e) -> raise e
     | exception e -> march_stack_pop (); raise e)

  | ECon (name, _, _) when March_caps.Scope_expr.is_cap_path name.txt ->
    (* A scope expression (ocap phase 5): Scope.literal / Scope.build. *)
    ensure_module_loaded "Scope";
    (match March_caps.Scope_expr.classify e with
     | March_caps.Scope_expr.Literal entries ->
       let text = match March_ast.Cap_request.request_of_entries entries with
         | "", _ -> "()" | t, _ -> t in
       apply (lookup "Scope.literal" env) [ VString text ]
     | March_caps.Scope_expr.Computed { kind; strings; options } ->
       let strs = List.map (fun x -> match eval_expr env x with
           | VString s -> s | _ -> eval_error "a scope argument must be a String") strings in
       let lst l = List.fold_right (fun x acc -> VCon ("Cons", [ VString x; acc ])) l (VCon ("Nil", [])) in
       let src o = match String.index_opt o '=' with
         | None -> o
         | Some i ->
           let k = String.sub o 0 i and v = String.sub o (i + 1) (String.length o - i - 1) in
           if k = "methods" then Printf.sprintf "%s(%s)" k (String.concat ", " (String.split_on_char ',' v))
           else Printf.sprintf "%s(%s)" k (March_ast.Cap_request.quote v) in
       apply (lookup "Scope.build" env) [ VString kind; lst strs; lst (List.map src options) ]
     | March_caps.Scope_expr.Not_scope ->
       eval_error "a capability path in expression position is not a scope expression")

  | ECon (name, args, con_sp) ->  (* E-Con — core-march.md §4.2 *)
    let arg_vals = List.map (eval_expr env) args in
    (* Strip any type qualifier from the constructor tag so that
       Result.Ok and Ok both produce VCon("Ok", …) at runtime. *)
    let bare_tag = match String.rindex_opt name.txt '.' with
      | Some i -> String.sub name.txt (i + 1) (String.length name.txt - i - 1)
      | None   -> name.txt
    in
    (* Collision-conditional module-qualified tag: when [bare_tag] is
       BOTH declared by a colliding type AND shares that ctor name with
       another candidate in the same collision group (see
       [colliding_ctor_type_by_module]'s doc comment), the tag becomes
       "<lexical module>.<type>.<ctor>" (e.g. "DcA.Thing.Shared") instead
       of the bare name — otherwise a same-shape ctor from a same-short-name
       type declared in a DIFFERENT module would be runtime-indistinguishable
       ([VCon]'s tag string IS its entire identity, unlike native which has a
       separate integer discriminant). [effective_module_prefix] (not the
       raw [current_doc_prefix]) supplies "the module this ECon was
       LEXICALLY written in", correct even when this site is evaluated
       later as part of a deferred closure body — see its doc comment.

       An explicitly qualified name (contains '.') is NOT necessarily
       already-resolved: the documented qualified-CONSTRUCTOR-reference
       syntax writes a MODULE prefix (mirrors the qualified-PATTERN syntax
       in specs/lang/pattern-matching.md, `Http.Ok(resp)`), so `B.Ok(s)`
       must resolve the SAME way a bare `Ok(s)` written lexically inside
       `B` would — see [match_pattern]'s [PatCon] arm, fixed identically
       (P0: builtin-ctor-collision-gap, 2026-07-22). Falls back to
       stripped-bare only when the qualifier is not a colliding module
       prefix (e.g. a plain `Type.Ctor` reference where "Type" is a type
       name, not a module — no [colliding_shared_ctor_type] entry exists for
       it). A NON-colliding or non-shared bare ctor (the overwhelming
       common case) takes the [None] branch and produces the byte-identical
       bare tag as before this change. *)
    let tag =
      match String.rindex_opt name.txt '.' with
      | Some i ->
        let qual = String.sub name.txt 0 i ^ "." in
        (match colliding_shared_ctor_type qual bare_tag with
         | Some short_type_name -> qual ^ short_type_name ^ "." ^ bare_tag
         | None -> bare_tag)
      | None ->
        let prefix = effective_module_prefix () in
        match colliding_shared_ctor_type prefix bare_tag with
        | Some short_type_name -> prefix ^ short_type_name ^ "." ^ bare_tag
        | None -> bare_tag
    in
    let tag =
      if String.equal tag bare_tag then
        Option.value ~default:tag (msg_tag_of_con bare_tag con_sp)
      else tag in
    VCon (tag, arg_vals)

  | ELam (params, body, _) ->  (* E-Lam — core-march.md §4.2 *)
    let param_names = List.map (fun p -> p.param_name.txt) params in
    VClosure (env, param_names, body, effective_module_prefix (), current_capture ())

  | EBlock (es, _) -> eval_block env es
    (* E-Blk-Last / E-Blk-Let / E-LetFn / E-Blk-Seq — core-march.md §4.2, see eval_block below *)

  | ELet (b, _) ->
    (* Standalone let (outside a block) — evaluate and ignore bindings.
       This shouldn't appear after desugaring except inside EBlock.
       (Not itself one of the block rules below — those apply to ELet
       encountered *inside* an EBlock's statement list; see E-Blk-Let.) *)
    eval_expr env b.bind_expr

  | EMatch (scrut, branches, sp) ->  (* E-Match — core-march.md §4.2, branch selection §4.3 *)
    check_reductions ();
    let v = eval_expr env scrut in
    eval_match env sp v branches

  | ETuple ([], _) -> VUnit           (* E-Tuple (k=0 alias to VUnit) — core-march.md §4.2 *)
  | ETuple (es, _) ->                 (* E-Tuple — core-march.md §4.2 *)
    VTuple (List.map (eval_expr env) es)

  | ERecord (fields, _) ->  (* E-Record — core-march.md §4.2 *)
    VRecord (List.map (fun (n, ex) -> (n.txt, eval_expr env ex)) fields)

  | ERecordUpdate (base, updates, _) ->  (* E-Update — core-march.md §4.2 *)
    let base_val = eval_expr env base in
    (match base_val with
     | VRecord fields ->
       let updated = List.map (fun (n, ex) -> (n.txt, eval_expr env ex)) updates in
       (* A functional update is only defined for fields that already exist
          on the base record's actual (runtime) shape — matches the compiled
          backend's march_record_update_dyn contract (runtime/march_extras.c),
          which panics rather than silently fabricating a new field.  Most
          call sites have a statically-known record type, so the typechecker
          (typecheck.ml's ERecordUpdate case, expand_record on a concrete
          TRecord) already rejects an unknown field name before this arm ever
          runs; this eval_error only fires for an update through an
          erased/generic base (record_from_list/record_put results, whose
          type is a bare TVar), which is exactly the case the typechecker
          cannot validate ahead of time. *)
       List.iter (fun (k, _) ->
           if not (List.mem_assoc k fields) then
             eval_error "record update: no field '%s' in record" k
         ) updated;
       (* Merge: updated fields override existing ones *)
       let new_fields = List.map (fun (k, v) ->
           match List.assoc_opt k updated with
           | Some v' -> (k, v')
           | None    -> (k, v)
         ) fields in
       VRecord new_fields
     | _ -> eval_error "record update on non-record value")

  | EField (ex, field, _) ->
    (* E-Field — core-march.md §4.2 (the record-field case below; module-path
       resolution here is a fidelity note in the spec prose, not a separate rule) *)
    (* First try to resolve as a module path (handles A.B.c chained access) *)
    let rec module_path_str = function
      | ECon (n, [], _) -> Some n.txt
      | EField (e2, f, _) ->
        (match module_path_str e2 with
         | Some prefix -> Some (prefix ^ "." ^ f.txt)
         | None -> None)
      | _ -> None
    in
    let qualified_lookup =
      match module_path_str ex with
      | Some prefix ->
        let key = prefix ^ "." ^ field.txt in
        (match List.assoc_opt key env with
         | Some _ as v -> v
         | None ->
           match Hashtbl.find_opt module_registry key with
           | Some _ as v -> v
           | None ->
             (* Try loading the module on demand from stdlib *)
             ensure_module_loaded prefix;
             Hashtbl.find_opt module_registry key)
      | None -> None
    in
    (match qualified_lookup with
     | Some v -> v
     | None ->
    (match eval_expr env ex with
     | VRecord fields ->
       (match List.assoc_opt field.txt fields with
        | Some v -> v
        | None   -> eval_error "record has no field '%s'" field.txt)
     | VCon (mod_name, []) ->
       (* Module member access: Mod.member — look up "Mod.member" in env *)
       let key = mod_name ^ "." ^ field.txt in
       (match List.assoc_opt key env with
        | Some v -> v
        | None ->
          (* Try loading on demand *)
          ensure_module_loaded mod_name;
          (match Hashtbl.find_opt module_registry key with
           | Some v -> v
           | None -> eval_error "no member '%s' in module '%s'" field.txt mod_name))
     | _ -> eval_error "field access on non-record value"))

  | ERestrict (es, body, sp) ->
    (* ocap phase 5: a ByRestrict(where) frame around [body], entered like
       [framed_call]'s (always: the interpreter has no drop rule).  A literal
       restrict's layer is built once per site; a computed one's at each entry
       from the union of its entries.  [where] is [<basename>:<line>] of the
       keyword, as the type checker and [Lower] spell it. *)
    let where_ = Filename.basename sp.file ^ ":" ^ string_of_int sp.start_line in
    ensure_module_loaded "Authority";
    ensure_module_loaded "Scope";
    let mk text =
      apply (lookup "Authority.restrict_layer" env) [ VString where_; VString text ] in
    let layer =
      match March_caps.Scope_expr.restrict_text es with
      | Some text ->
        let key = (sp.file, sp.start_line, sp.start_col, text) in
        (match Hashtbl.find_opt restrict_layers key with
         | Some l -> l
         | None ->
           let l = mk text in
           if Hashtbl.length restrict_layers >= !restrict_layers_cap then
             Hashtbl.reset restrict_layers;
           Hashtbl.replace restrict_layers key l; l)
      | None ->
        let entries = List.filter (function ETuple ([], _) -> false | _ -> true) es in
        let scopes = List.map (eval_expr env) entries in
        let union = lookup "Scope.union" env in
        let u = match scopes with
          | [] -> eval_error "a computed restrict with no entries"
          | a :: rest -> List.fold_left (fun acc v -> apply union [ acc; v ]) a rest in
        mk (match apply (lookup "Scope.text" env) [ u ] with
            | VString t -> t
            | _ -> eval_error "Scope.text: expected a string")
    in
    let saved = apply (lookup "Authority.enter_fn" env) [ layer ] in
    Fun.protect ~finally:(fun () -> Eval_builtins.cap_slot := saved)
      (fun () -> eval_expr env body)

  | EMock (es, h, body, _) ->
    (* ocap phase 7: register the handler record and push a ByMock(id)
       layer around [body], as [Lower.lower_mock] does.  A partial record
       literal needs no completing here: the interceptable builtins
       ([mock_intercept]) read an absent field as [None]. *)
    ensure_module_loaded "Authority";
    let text = match March_caps.Scope_expr.restrict_text es with
      | Some t -> t
      | None -> eval_error "a mock's scope must be literal" in
    if !Eval_runtime.mock_fns = None then
      Eval_runtime.mock_fns :=
        Some (lookup "Authority.mock_for" env, lookup "Authority.mock_fallthrough" env);
    let id = Eval_runtime.mock_register (eval_expr env h) in
    let layer = apply (lookup "Authority.mock_layer" env) [ VInt id; VString text ] in
    let saved = apply (lookup "Authority.enter_fn" env) [ layer ] in
    Fun.protect ~finally:(fun () -> Eval_builtins.cap_slot := saved)
      (fun () -> eval_expr env body)

  | EIf (cond, then_, else_, sp) ->
    (match eval_expr env cond with
     | VBool true  ->  (* E-If-T — core-march.md §4.2 *)
       (if !March_coverage.Coverage.coverage_enabled then
         March_coverage.Coverage.record_branch sp true);
       eval_expr env then_
     | VBool false ->  (* E-If-F — core-march.md §4.2 *)
       (if !March_coverage.Coverage.coverage_enabled then
         March_coverage.Coverage.record_branch sp false);
       eval_expr env else_
     | _           -> eval_error "if condition must be a boolean")

  | ECond (arms, _) ->
    let rec go = function
      | [] -> eval_error "non-exhaustive `match do` — no arm matched"
        (* E-Cond-Fail — core-march.md §4.2 *)
      | (cond_e, body_e) :: rest ->
        (match eval_expr env cond_e with
         | VBool true  -> eval_expr env body_e  (* E-Cond-Sel — core-march.md §4.2 *)
         | VBool false -> go rest                (* E-Cond-Sel — core-march.md §4.2 *)
         | _           -> eval_error "`match do` condition must be Bool")
    in
    go arms

  | EPipe _ ->
    eval_error "pipe expression reached evaluator (should be desugared)"

  | ESigil _ ->
    eval_error "sigil expression reached evaluator (should be desugared)"
  | ERefineMsg _ ->
    eval_error "refinement message reached evaluator (desugar strips it from predicates)"

  | EResultRef _ ->
    raise (Eval_error "EResultRef reached evaluator — substitution missing")

  | EDbg (None, _) ->
    (* Unconditional breakpoint: pause and open debug REPL. *)
    (match !debug_ctx with
     | Some ctx when ctx.dc_enabled ->
       (match ctx.dc_on_dbg with
        | Some f -> f env
        | None   -> ())
     | _ -> ());
    VUnit

  | EDbg (Some inner, sp) ->
    let v = eval_expr env inner in
    (match !debug_ctx with
     | Some ctx when ctx.dc_enabled ->
       (match v with
        | VBool b ->
          (* Conditional breakpoint: pause only when true. *)
          if b then (match ctx.dc_on_dbg with Some f -> f env | None -> ())
        | _ ->
          (* Value trace: print to stderr and return the value. *)
          Printf.eprintf "[dbg] %s:%d:%d = %s\n%!"
            sp.March_ast.Ast.file sp.March_ast.Ast.start_line
            sp.March_ast.Ast.start_col (value_to_string v))
     | _ -> ());
    v

  | EAnnot (ex, _, _) -> eval_expr env ex

  | EAtom (a, [], _) -> VAtom a  (* E-Atom-0 — core-march.md §4.2 *)
  | EAtom (a, args, _) ->        (* E-Atom-N — core-march.md §4.2 *)
    let arg_vals = List.map (eval_expr env) args in
    VCon (a, arg_vals)

  | ESpawn (actor_expr, _) ->
    (* spawn(A, a, b): the `init` arguments (D24) ride as the name ctor's
       args (see ast.ml) and are evaluated here, at the spawn site. *)
    let actor_name, init_arg_exprs = match actor_expr with
      | EVar n            -> (n.txt, [])
      | ECon (n, args, _) -> (n.txt, args)
      | _ -> eval_error "spawn: expected actor name (got complex expression)"
    in
    let init_args = List.map (eval_expr env) init_arg_exprs in
    (match Hashtbl.find_opt actor_defs_tbl actor_name with
     | None -> eval_error "spawn: unknown actor '%s'" actor_name
     | Some (def, env_ref) ->
       let pid = !next_pid in
       next_pid := pid + 1;
       (match !Eval_prim.capture_oracle with Some o -> o.co_spawned pid | None -> ());
       (* The actor's own `init` params, in scope in its init expression and
          in its supervise block's child `init` arguments. *)
       let init_names =
         List.map (fun (p : param) -> p.param_name.txt) def.actor_init_params in
       if List.length init_names <> List.length init_args then
         eval_error "actor %s: its init takes %d argument%s, but spawn supplied %d"
           actor_name (List.length init_names)
           (if List.length init_names = 1 then "" else "s") (List.length init_args);
       let init_env = List.combine init_names init_args @ !env_ref in
       (* ocap phase 4: the spawner's authority, for life; ocap phase 6: a
          granted package's actor intersects it with the grant, and its init
          runs under it too. *)
       let authority = !Eval_runtime.spawn_authority_hook def in
       (* Phase 2: if this actor is a supervisor, spawn children first and
          inject their pids into the init state. *)
       let init_state = with_authority authority (fun () -> match def.actor_supervise with
         | None ->
           eval_expr init_env def.actor_init
         | Some sup_cfg ->
           (* Spawn each child and collect (field_name -> pid) *)
           let child_pids = List.map (fun sf ->
             let child_actor_name = match sf.sf_ty with
               | TyCon (n, []) -> n.txt
               | _ -> eval_error "supervise: child type must be a simple actor name"
             in
             match Hashtbl.find_opt actor_defs_tbl child_actor_name with
             | None -> eval_error "spawn supervisor: unknown child actor '%s'" child_actor_name
             | Some (child_def, child_env_ref) ->
               (* `Child name(args)`: the child's init arguments (D24),
                  evaluated once here and kept on the instance so a restart
                  re-supplies them. *)
               let child_args = List.map (eval_expr init_env) sf.sf_init_args in
               (* Spawned here, by the supervisor's spawn: under the
                  authority in force at it, which every restart restores. *)
               let child_authority = !Eval_runtime.spawn_authority_hook child_def in
               let child_init_state =
                 with_authority child_authority (fun () ->
                     eval_actor_init_state child_env_ref child_def child_actor_name child_args) in
               let child_pid = !next_pid in
               next_pid := child_pid + 1;
               let child_inst = {
                 ai_name = child_actor_name; ai_def = child_def;
                 ai_env_ref = child_env_ref; ai_authority = child_authority;
                 ai_init_args = child_args;
                 ai_state = child_init_state; ai_alive = true;
                 ai_terminal_reason = Normal;
                 ai_monitors = []; ai_mailbox = Queue.create ();
                 ai_draining = false; ai_self_stop = None; ai_blocked = false;
                 ai_supervisor = Some pid;
                 ai_restart_count = []; ai_epoch = 0;
                 ai_resources = [];
                 ai_linear_values = [];
                 ai_mbox_limit = 0; ai_mbox_policy = 0;
                 ai_slices = 0; ai_msgs_in = 0; ai_msgs_out = 0 } in
               Hashtbl.add actor_registry child_pid child_inst;
               (* A child that is itself a supervisor starts its own children. *)
               Eval_runtime.start_supervised_children child_pid;
               (sf.sf_name.txt, child_pid)
           ) sup_cfg.sc_fields in
           (* Build init state: start from declared init, then overlay child pids *)
           let base_state = eval_expr init_env def.actor_init in
           (match base_state with
            | VRecord fields ->
              (* Replace fields that correspond to child actors with their pids *)
              let updated = List.map (fun (fname, fval) ->
                match List.assoc_opt fname child_pids with
                | Some cpid -> (fname, VInt cpid)
                | None -> (fname, fval)
              ) fields in
              (* Also add any child pids not in the record *)
              let extras = List.filter_map (fun (fname, cpid) ->
                if List.assoc_opt fname fields = None
                then Some (fname, VInt cpid)
                else None
              ) child_pids in
              VRecord (updated @ extras)
            | _ ->
              (* Non-record state: just use the init as-is *)
              base_state))
       in
       let inst = { ai_name     = actor_name; ai_def = def; ai_env_ref = env_ref;
                    ai_authority = authority;
                    ai_init_args = init_args;
                    ai_state    = init_state; ai_alive = true;
                    ai_terminal_reason = Normal;
                    ai_monitors = []; ai_mailbox = Queue.create ();
                    ai_draining = false; ai_self_stop = None; ai_blocked = false;
                    ai_supervisor = None; ai_restart_count = [];
                    ai_epoch = 0; ai_resources = [];
                    ai_linear_values = [];
                    ai_mbox_limit = 0; ai_mbox_policy = 0;
                 ai_slices = 0; ai_msgs_in = 0; ai_msgs_out = 0 } in
       Hashtbl.add actor_registry pid inst;
       (* `mailbox N policy` on the declaration: the same binding
          Actor.set_queue_limit makes, applied at every spawn of this actor.
          policy 3 (block_sender) is refused exactly as the builtin refuses
          it: the interpreter cannot park a sender. *)
       (match def.actor_mailbox with
        | None -> ()
        | Some (_, 3) ->
          eval_error
            "actor %s: `mailbox N block_sender` needs the native scheduler, which \
             parks the sender; the interpreter cannot. Compile this program, or \
             declare drop_new / drop_old under `march run`." actor_name
        | Some (limit, policy) ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst -> inst.ai_mbox_limit <- limit; inst.ai_mbox_policy <- policy
           | None -> ()));
       VPid pid)

  | ESend (cap_expr, msg_expr, _) ->
    check_reductions ();
    let pid_val = eval_expr env cap_expr in
    let msg_val = eval_expr env msg_expr in
    (match pid_val with
     | VPid pid ->
       (match Hashtbl.find_opt actor_registry pid with
        | None -> VCon ("None", [])  (* dead/unknown actor: fire-and-forget, silently drop *)
        | Some inst when not (Eval_runtime.mailbox_accepts inst) -> VCon ("None", [])  (* actor was killed: drop *)
        | Some inst ->
          (* Phase 4: async — push message to mailbox, do not dispatch inline.
             Only constructor values (VCon/VAtom) are valid messages. *)
          (match msg_val with
           | VCon _ | VAtom _ ->
             mailbox_enqueue inst msg_val;
             VCon ("Some", [VUnit])
           | _ ->
             eval_error "send: message must be a constructor value, got %s"
               (value_to_string msg_val)))
     | VCap (pid, cap_epoch) ->
       (* Capability-based send: validate epoch and revocation before enqueuing. *)
       (match Hashtbl.find_opt actor_registry pid with
        | None -> VCon ("None", [])
        | Some inst when not (Eval_runtime.mailbox_accepts inst) -> VCon ("None", [])
        | Some inst when inst.ai_epoch <> cap_epoch ->
          eval_error "send: capability epoch mismatch — cap has epoch %d, actor is at epoch %d"
            cap_epoch inst.ai_epoch
        | _ when Hashtbl.mem revocation_table (pid, cap_epoch) ->
          eval_error "send: capability (pid=%d, epoch=%d) has been revoked" pid cap_epoch
        | Some inst ->
          (match msg_val with
           | VCon _ | VAtom _ ->
             mailbox_enqueue inst msg_val;
             VCon ("Some", [VUnit])
           | _ ->
             eval_error "send: message must be a constructor value, got %s"
               (value_to_string msg_val)))
     | _ ->
       eval_error "send: first argument must be a Pid or Cap, got %s"
         (value_to_string pid_val))

  | ELetFn (name, params, _, body, _) ->
    (* ELetFn as a standalone expression: return the closure (for e.g. last expr in block) *)
    let param_names = List.map (fun p -> p.param_name.txt) params in
    let env_ref = ref env in
    let defn_prefix = effective_module_prefix () in
    let cap = current_capture () in
    let rec_v = VBuiltin ("<rec:" ^ name.txt ^ ">", fun args ->
      let call_env = !env_ref in
      apply (VClosure (call_env, param_names, body, defn_prefix, cap)) args) in
    let env' = (name.txt, rec_v) :: env in
    env_ref := env';
    rec_v

  | ELetQ (p, result_expr, cont, _) ->
    (match eval_expr env result_expr with
     | VCon ("Ok", [v]) ->
       let env' = match match_pattern v p with
         | Some bs -> bs @ env
         | None -> eval_error "let? pattern match failed (unreachable after typecheck)"
       in
       eval_expr env' cont
     | (VCon ("Err", _)) as err -> err
     | other ->
       eval_error "let? expected a Result value, got %s" (value_to_string other))

  | ELetStar (p, result_expr, cont, _) ->
    (* Dynamic counterpart of TIR lowering's static `M.flat_map(result_expr,
       fn p -> cont end)` expansion (lib/tir/lower.ml): the interpreter has
       no compile-time type info, so it dispatches on the RUNTIME value's
       type instead, via [type_name_of_value] (the same primitive `hash`/
       `to_json`'s dynamic dispatch above uses), then looks up `<Type>.
       flat_map` through the ordinary qualified-name env lookup every
       `Module.member` call already goes through. The continuation is
       passed to it as a plain [VBuiltin] closure -- [apply] dispatches a
       [VBuiltin] exactly like a March closure, so `flat_map`'s own March
       body calling `f(x)` invokes this OCaml callback transparently. *)
    let v = eval_expr env result_expr in
    let flat_map_fn =
      match type_name_of_value v with
      | Some head_name -> lookup (head_name ^ ".flat_map") env
      | None -> eval_error "let*: cannot determine the type of `%s`" (value_to_string v)
    in
    let k = VBuiltin ("$letstar_k", function
        | [x] ->
          (match match_pattern x p with
           | Some bs -> eval_expr (bs @ env) cont
           | None -> eval_error "let* pattern match failed (unreachable after typecheck)")
        | args -> eval_error "let* continuation: expected 1 argument, got %d" (List.length args))
    in
    apply flat_map_fn [v; k]

  (* Proof hints are erased before anything runs ([Lemma_erase]); a tree that
     reaches the interpreter unerased (a REPL fragment) treats them the same
     way: a `with fuel` body runs, the rest is unit. *)
  | EProof (PWithFuel (_, _, body), _) -> eval_block env body
  | EProof (_, _) -> VUnit
  | EAssert (inner, _) ->
    (* A failed assertion raises a rendered report
       (lib/errors/test_report.ml): the header with the asserted expression
       under a caret, and for a comparison both sides by their source text,
       with the first difference of an `==` marked.  A compiled program
       prints the same report (Lower_expr's EAssert arm, march_assert.c). *)
    let module R = March_errors.Test_report in
    let printed = function
      | VString s -> R.quote s
      | v -> show_dispatch v
    in
    let src e = R.operand_source ~span:(span_of_expr e) e in
    (match inner with
     | EApp (EVar op_name, [lhs; rhs], _) when List.mem op_name.txt R.comparison_ops ->
       let lv = eval_expr env lhs in
       let rv = eval_expr env rhs in
       let op_fn = lookup op_name.txt env in
       (match apply op_fn [lv; rv] with
        | VBool true -> VUnit
        | _ ->
          let header = R.assert_header ~span:(span_of_expr inner) ~op:op_name.txt in
          raise (Assert_failure
                   (R.compare_report ~header ~op:op_name.txt ~lsrc:(src lhs)
                      ~rsrc:(src rhs) (printed lv) (printed rv))))
     | _ ->
       (match eval_expr env inner with
        | VBool true -> VUnit
        | _ -> raise (Assert_failure (R.assert_header ~span:(span_of_expr inner) ~op:""))))

(** Evaluate a match expression: try each branch until one matches.
    [match_span] is the span of the [EMatch] node, used for coverage arm tracking.

    This is the operational semantics of Core March's branch selection —
    see `specs/lang/core-march.md` §4.3. Branch selection: first-match-wins,
    guard, Match_failure — §4.3. *)
and eval_match (env : env) (match_span : span) (v : value) (branches : branch list) : value =
  let rec go arm_idx = function
    | [] ->
      (* exhaustiveness / no-match: raises Match_failure — §4.3 *)
      raise (Match_failure
               (Printf.sprintf "Non-exhaustive pattern match: no branch matched the value %s.\nAdd a catch-all `_ -> ...` arm, or handle this case explicitly."
                  (value_to_string v)))
    | br :: rest ->
      (match match_pattern v br.branch_pat with
       | None -> go (arm_idx + 1) rest  (* pattern failed to match: try next branch — §4.3 *)
       | Some bindings ->
         let env' = bindings @ env in  (* pattern-extended environment — §4.3 *)
         (* Check guard if present *)
         let guard_ok = match br.branch_guard with
           | None   -> true  (* no guard: branch selected outright — §4.3 *)
           | Some g ->
             (match eval_expr env' g with
              | VBool b -> b  (* guard evaluated in pattern-extended env — §4.3 *)
              | _       -> eval_error "guard must evaluate to a boolean")
         in
         if guard_ok then begin
           (* first-match-wins: this is the selected branch — §4.3 *)
           (if !March_coverage.Coverage.coverage_enabled then
             March_coverage.Coverage.record_arm match_span arm_idx);
           eval_expr env' br.branch_body
         end else go (arm_idx + 1) rest)  (* false guard: try next branch, does not fail the whole match — §4.3 *)
  in
  go 0 branches

(** Editor-driven (DAP) pause check. Consulted on every evaluated expression
    when a debug context with an [dc_on_pause] callback is installed.

    Stops (calls [dc_on_pause], which blocks until the controller assigns the
    next [dc_step] and resumes) when the current source line first becomes
    active and either a breakpoint sits on it or the active step mode says so.
    Tracking the last line — updated on every call — gives line-granular
    stepping (no stop on each sub-expression of a line) while still re-stopping
    when control loops back to the same line. *)
and maybe_pause (ctx : debug_ctx) (env : env) (e : expr) : unit =
  match ctx.dc_on_pause with
  | None -> ()
  | Some on_pause ->
    let sp = span_of_expr e in
    let line = sp.start_line in
    if line <= 0 then ()
    else begin
      let key = (sp.file, line) in
      let line_changed = ctx.dc_last_line <> Some key in
      ctx.dc_last_line <- Some key;
      let hit_bp = line_changed && Hashtbl.mem ctx.dc_breakpoints key in
      let step_stop =
        match ctx.dc_step with
        | Run        -> false
        | Pause      -> true
        | StepInto   -> line_changed
        | StepOver d -> line_changed && ctx.dc_depth <= d
        | StepOut  d -> line_changed && ctx.dc_depth <  d
      in
      if step_stop || hit_bp then on_pause env sp
    end

(** Tracing wrapper around [eval_expr_inner].
    When debug mode is active, records a [trace_frame] for every evaluation step.
    When [!debug_ctx] is None, this is a single pointer deref — zero overhead.
    Coverage recording is gated by [March_coverage.Coverage.coverage_enabled]. *)
and eval_expr (env : env) (e : expr) : value =
  (if !March_coverage.Coverage.coverage_enabled then
    March_coverage.Coverage.record_expr (span_of_expr e));
  match !debug_ctx with
  | None | Some { dc_enabled = false; _ } ->
    eval_expr_inner env e
  | Some ctx ->
    maybe_pause ctx env e;
    let outcome =
      try `Ok (eval_expr_inner env e)
      with exn -> `Err exn
    in
    let (result_v, exn_s) = match outcome with
      | `Ok v  -> (Some v, None)
      | `Err e -> (None, Some (Printexc.to_string e))
    in
    let frame = { tf_expr   = e;
                  tf_env    = env;
                  tf_result = result_v;
                  tf_exn    = exn_s;
                  tf_actor  = snapshot_actors ();
                  tf_span   = span_of_expr e;
                  tf_depth  = ctx.dc_depth } in
    ring_push ctx.dc_trace frame;
    (match outcome with
     | `Ok v   -> v
     | `Err exn -> raise exn)

(* =================================================================
   §9  Phase 2/3: Initialize eval_expr_hook for supervisor restarts
   ================================================================= *)

let () = eval_expr_hook := eval_expr
let () = apply_hook := apply
let () = iface_dispatch_hook := apply


(* =================================================================
   §10  Task builtins
   These are defined after [apply] so they can call it directly.
   ================================================================= *)

(** The number of reductions consumed during the most recent call to
    [eval_with_reduction_tracking]. *)
let last_reduction_count : int ref = ref 0

(** Reset all scheduler/task state. Call between test runs. *)
let reset_scheduler_state () : unit =
  clear_global_tail ();
  Hashtbl.clear task_registry;
  next_task_id := 0;
  Hashtbl.clear actor_registry;
  Hashtbl.clear named_registry;
  Hashtbl.clear reg_names_pending;
  pending_timers := [];
  Hashtbl.clear actor_defs_tbl;
  Hashtbl.reset handler_actors;
  Hashtbl.reset variant_ctor_names;
  Hashtbl.reset msg_qualified_types;
  Hashtbl.reset impl_tbl;
  Hashtbl.reset iface_method_tbl;
  Hashtbl.reset ctor_type_tbl;
  Hashtbl.reset ctor_qualified_type_tbl;
  Hashtbl.reset ambiguous_ctor_tags;
  Hashtbl.reset ctor_arity_tbl;
  Hashtbl.reset bare_slot_exact;
  Hashtbl.reset type_collision_set;
  Hashtbl.reset colliding_ctor_type_by_module;
  Hashtbl.reset entry_builtin_shadow;
  closure_prefix_override := None;
  (* Pre-register builtin constructor → type mappings so Show dispatch works *)
  List.iter (fun (ctor, ty) -> Hashtbl.replace ctor_type_tbl ctor ty)
    [ "Ok", "Result"; "Err", "Result"
    ; "Some", "Option"; "None", "Option"
    ; "Cons", "List";  "Nil",  "List" ];
  Hashtbl.reset record_type_tbl;
  Hashtbl.reset protocol_roles_tbl;
  next_pid := 0;
  next_monitor_id := 0;
  current_pid := None;
  reduction_ctx := None;
  last_reduction_count := 0;
  dropped_messages_count := 0;
  Hashtbl.clear process_registry;
  Hashtbl.clear pid_to_registry_name;
  Hashtbl.clear dyn_sup_registry;
  Hashtbl.clear dyn_sup_vpid_map;
  dyn_sup_next_vpid := (-1);
  app_spawn_order := [];
  shutdown_requested := false;
  Hashtbl.clear revocation_table;
  Hashtbl.clear pending_replies;
  Hashtbl.clear pending_reply_times;
  Hashtbl.clear open_calls;
  Hashtbl.clear call_failures;
  next_call_ref := 0;
  logger_level := 1;
  logger_fields := [];
  logger_appenders := [];
  Hashtbl.clear logger_module_levels;
  Hashtbl.clear vault_registry;
  Hashtbl.clear vault_name_registry;
  vault_next_id := 0;
  Hashtbl.clear ffi_type_decl_tbl;
  Hashtbl.clear ffi_resource_tbl

(* NOTE: debug_ctx actor event logging is intentionally not reproduced here.
   The old ESend recorded ame_state_before/ame_state_after. When actor debug
   tracing is needed, add the same pattern inside the handler dispatch block below. *)

(** Deliver every [pending_timers] entry whose deadline has passed (real
    wall-clock time, [Unix.gettimeofday]) and drop the rest of this pass's
    bookkeeping for it either way — a fired-or-cancelled entry is removed
    from [pending_timers] regardless of which happened. A cancelled entry's
    message is simply not delivered (OCaml's GC reclaims [tt_msg]; there is
    no explicit dtor to run here the way the compiled runtime needs one, per
    march_sched_set_msg_dtor's doc comment — the interpreter has no separate
    RC to release). A target that died or was never spawned is treated the
    same as march_send/actor_cast already treat it: the message is simply
    dropped.

    Called once per [run_scheduler] pass (see below), so [run_until_idle]
    delivers any timer that's already due — but does NOT wait for one that
    isn't: a pass where nothing else changes and no timer is due yet lets
    the pass loop's [changed] stay false and [run_scheduler] return, exactly
    mirroring the compiled runtime's march_sched_wait_idle design decision
    (see its doc comment in runtime/march_scheduler.c) that a pending
    send_after should not block that primitive. *)
let timer_service_tick () =
  if !pending_timers <> [] then begin
    let now = Unix.gettimeofday () *. 1000. in
    let due, still_pending =
      List.partition (fun t -> t.tt_cancelled || now >= t.tt_fire_at) !pending_timers
    in
    pending_timers := still_pending;
    List.iter (fun t ->
        if not t.tt_cancelled then
          match Hashtbl.find_opt actor_registry t.tt_target with
          | Some inst when inst.ai_alive -> mailbox_enqueue inst t.tt_msg
          | _ -> ()
      ) due
  end

(** Actors whose handler is running right now.  A handler that calls
    [Actor.call] pumps the scheduler from inside itself (actor_call's
    [run_scheduler_hook]), and that nested pass used to run the SAME actor's
    next messages re-entrantly, in the middle of the handler: their output
    came before the call's, and the in-flight handler's result then
    overwrote the state they had produced.  An actor handles one message at
    a time, as the compiled runtime does (its call holds the actor's other
    messages until the reply comes); a nested pass skips a busy actor and
    its messages wait in its mailbox.
    specs/progress/2026-09-18-actor-call-in-handler-takes-own-messages.md *)
let busy_actors : (int, unit) Hashtbl.t = Hashtbl.create 8

(** Drain all actor mailboxes cooperatively.
    Each pass iterates over all live actors; for each with a non-empty mailbox
    it pops one message, finds the matching [on Msg] handler, and runs it.
    Repeats until a full pass produces no work (all mailboxes empty). *)
let run_scheduler () = Eval_prim.with_shutdown_consumer @@ fun () ->
  let changed = ref true in
  while !changed && not !shutdown_requested do
    changed := false;
    timer_service_tick ();
    (* Drain deferred OS-signal watchers (Signal.watch): apply each pending
       handler on a normal green-thread stack, coalescing repeats to one call.
       The handler is typed [() -> ()] but may be spelled [fn -> body] (0-arg)
       or [fn _ -> body] (1-arg unit discard) — apply with the matching arity. *)
    for code = 0 to 4 do
      if signal_pending.(code) then begin
        signal_pending.(code) <- false;
        match signal_watchers.(code) with
        | Some handler ->
          (try
             ignore (match handler with
               | VClosure (_, [], _, _, _) -> apply handler []
               | _                   -> apply handler [VUnit])
           with exn ->
             Printf.eprintf "signal watcher (code %d) raised: %s\n%!"
               code (Printexc.to_string exn));
          changed := true
        | None -> ()
      end
    done;
    (* Snapshot current pids to avoid issues with new actors spawned mid-pass *)
    let pids = Hashtbl.fold (fun pid _ acc -> pid :: acc) actor_registry [] in
    List.iter (fun pid ->
      match Hashtbl.find_opt actor_registry pid with
      | None -> ()
      | Some inst when not inst.ai_alive -> ()
      | Some inst when Queue.is_empty inst.ai_mailbox -> ()
      | Some _ when Hashtbl.mem busy_actors pid -> ()
      (* Blocked in a receive() with nothing new behind the message whose
         handler is waiting: a retry could only block again ([ai_blocked]). *)
      | Some inst when inst.ai_blocked && Queue.length inst.ai_mailbox <= 1 -> ()
      | Some inst ->
        inst.ai_blocked <- false;
        let msg = Queue.pop inst.ai_mailbox in
        (* Observe counters: one handler run, one message received (undone
           below if the handler blocks and the message goes back). *)
        inst.ai_slices <- inst.ai_slices + 1;
        inst.ai_msgs_in <- inst.ai_msgs_in + 1;
        (* Observe plan R4: an inspect request, answered here between
           handlers, never dispatched (and not counted as a message). *)
        (match msg with
         | VCon ("$sys_inspect", [VInt ref_id]) ->
           inst.ai_slices <- inst.ai_slices - 1;
           inst.ai_msgs_in <- inst.ai_msgs_in - 1;
           (* "{ f1: to_string(v1), ... }" in declaration order: the text
              the compiled Name_inspect builds (lib/tir/lower_actor.ml). *)
           let render () =
             let fields = match inst.ai_state with VRecord kvs -> kvs | _ -> [] in
             let decl = List.map (fun (f : March_ast.Ast.field) ->
                 (f.fld_name.txt, March_ast.Ast.inspect_field_placeholder f.fld_ty))
                 inst.ai_def.actor_state in
             match decl with
             | [] -> "{}"
             | _ ->
               "{ " ^ String.concat ", " (List.map (fun (n, placeholder) ->
                   n ^ ": " ^ (match placeholder, List.assoc_opt n fields with
                       | Some text, _ -> text
                       | None, Some v -> show_dispatch v
                       | None, None -> "?")) decl) ^ " }"
           in
           (* A render that panics (a field type's own Show) answers Err;
              the actor carries on, as compiled (actor_answer_inspect). *)
           let answer =
             match render () with
             | text -> VCon ("Ok", [VString text])
             | exception (Stack_overflow | Out_of_memory as e) -> raise e
             | exception e ->
               clear_march_stack ();
               VCon ("Err", [VString ("render failed: " ^ Printexc.to_string e)])
           in
           Hashtbl.replace pending_replies ref_id answer;
           Hashtbl.replace pending_reply_times ref_id (Unix.gettimeofday () *. 1000.);
           changed := true
         | _ ->
        let (msg_tag, msg_args) = match msg with
          | VCon (tag, args) -> (tag, args)
          | VAtom tag        -> (tag, [])
          | _ ->
            Printf.eprintf "run_scheduler: dropping malformed message from actor %d: %s\n"
              pid (value_to_string msg);
            ("__drop__", [])
        in
        if msg_tag <> "__drop__" then
          (match handler_for_msg inst.ai_name inst.ai_def.actor_handlers msg_tag with
           | None ->
             (* No handler for this message (or another actor's, or a
                variant, see [handler_for_msg]): drop it.  Consuming it is
                progress: without [changed], a pass whose only work was a drop
                ended [run_until_idle] with later messages still queued. *)
             changed := true
           | Some handler ->
             if List.length handler.ah_params <> List.length msg_args then
               Printf.eprintf "run_scheduler: handler '%s' arity mismatch for actor %d\n%!"
                 (strip_msg_qual msg_tag) pid
               (* Arity mismatch: message consumed but actor not crashed.
                  The message is lost and the actor continues with unchanged state.
                  This is intentional: a mismatch is a programming error, but crashing
                  the actor would mask the original bug. *)
             else begin
               let prev_pid = !current_pid in
               current_pid := Some pid;
               let param_bindings =
                 List.map2 (fun p v -> (p.param_name.txt, v))
                   handler.ah_params msg_args
               in
               (* `self` is a handler-scoped variable holding this actor's
                  pid, as the typechecker binds it.  Without this binding a
                  bare `self` resolved to the global `self` BUILTIN -- a
                  function value, not a pid -- so `send(self, m)` raised,
                  crash_actor swallowed it, and the handler silently stopped
                  at the send with the process still exiting 0.  After the
                  params, so a param named `self` shadows it, as in the
                  typechecker. *)
               let handler_env =
                 [("state", inst.ai_state)] @ param_bindings
                 @ [("self", VPid pid)] @ !(inst.ai_env_ref)
               in
               Hashtbl.replace busy_actors pid ();
               let stack_base = List.length (get_march_stack ()) in
               (match Fun.protect
                        ~finally:(fun () -> Hashtbl.remove busy_actors pid)
                        (fun () ->
                           (* Under the actor's own authority, not the
                              pass's caller's (ocap phase 4, design §7). *)
                           Eval_prim.oracle_actor pid (fun () ->
                           Eval_runtime.with_actor_authority inst.ai_authority
                             (fun () -> !eval_expr_hook handler_env handler.ah_body)))
                with
                | new_state ->
                  inst.ai_state <- new_state;
                  changed := true;  (* mark progress only on success *)
                  (* A handler that stopped its own actor: finish the stop
                     now that the state it returned is installed. *)
                  if inst.ai_self_stop <> None then begin
                    current_pid := prev_pid;
                    Eval_runtime.finish_self_stop pid
                  end
                | exception BlockedOnReceive ->
                  (* The handler called receive() but the mailbox was empty at
                     that point.  Put the triggering message back at the front
                     of the mailbox so the handler retries on a later pass.
                     Do NOT set [changed := true] — no forward progress was made.
                     LIMITATION: only the FIRST receive() call in a handler is
                     safe.  If a handler calls receive() twice and the second one
                     blocks, the first message has already been consumed and is
                     lost — re-queueing only restores the outer message.  Handlers
                     that need multiple messages should use a recursive pattern
                     where each receive() is the first operation in its own
                     handler body. *)
                  inst.ai_slices <- inst.ai_slices - 1;
                  inst.ai_msgs_in <- inst.ai_msgs_in - 1;
                  inst.ai_blocked <- true;
                  let front_q = Queue.create () in
                  Queue.push msg front_q;
                  Queue.transfer inst.ai_mailbox front_q;
                  inst.ai_mailbox <- front_q
                | exception exn ->
                  (* Handler raised an exception: crash the actor.
                     Clear the march stack so leaked frames from this handler
                     don't pollute the backtrace of the next crash. *)
                  diag_report_crash ~base:stack_base
                    ~kind:(if inst.ai_supervisor <> None then 1 else 0)
                    ~pid ~supervised:(inst.ai_supervisor <> None)
                    ~outer:(strip_msg_qual msg_tag) exn;
                  (if inst.ai_supervisor = None then
                     let st = get_march_stack () in
                     let rec take n = function
                       | x :: rest when n > 0 -> x :: take (n - 1) rest
                       | _ -> [] in
                     !actor_crash_hook ~actor:inst.ai_name ~tag:(strip_msg_qual msg_tag) ~args:msg_args
                       ~state:inst.ai_state
                       ~frames:(take (List.length st - stack_base) st) exn);
                  clear_march_stack ();
                  crash_actor pid (Printexc.to_string exn));
               current_pid := prev_pid
             end))
    ) pids
  done

let () = run_scheduler_hook := run_scheduler
(* stop_actor (Eval_runtime) drains a stopping actor's mailbox by pumping the
   scheduler, which is defined here, above it. *)
let () = Eval_runtime.drain_hook := run_scheduler

(* =================================================================
   §11  App / Supervisor machinery
   ================================================================= *)

(** Internal helper: create a task entry for an already-completed result. *)
let make_task_entry tid result thunk =
  { te_id = tid; te_result = result; te_thunk = thunk; te_cancelled = false;
    te_observed = false }

(** Task builtins: spawn, await, await_unwrap, yield, and cancel tokens.
    Placed after [apply] because [task_spawn] calls [apply] to eagerly
    execute the thunk (Phase 1: single-threaded cooperative scheduler). *)
let task_builtins : env =
  [ ("task_spawn", VBuiltin ("task_spawn", function
      | [thunk] ->
        let tid = !next_task_id in
        next_task_id := tid + 1;
        (* Phase 1: eagerly evaluate the thunk.
           Phase 2+ will enqueue on the run queue instead. *)
        (* Thunks are (Int -> a) — pass dummy 0 arg. *)
        let result = apply thunk [VInt 0] in
        let entry = make_task_entry tid (Some result) thunk in
        Hashtbl.add task_registry tid entry;
        VTask tid
      | _ -> eval_error "task_spawn: expected 1 argument (a function)"))

  ; ("task_await", VBuiltin ("task_await", function
      | [VTask tid] ->
        (match Hashtbl.find_opt task_registry tid with
         | Some entry when entry.te_cancelled ->
           VCon ("Err", [VString "cancelled"])
         | Some entry ->
           (match entry.te_result with
            | Some v -> entry.te_observed <- true; VCon ("Ok", [v])
            | None -> VCon ("Err", [VString "task not completed"]))
         | None -> VCon ("Err", [VString (Printf.sprintf "unknown task %d" tid)]))
      | _ -> eval_error "task_await: expected 1 argument (a Task)"))

  (* Non-blocking task_await.  The interpreter runs a task to completion at
     spawn, so a poll always finds it finished and answers Some of exactly
     what task_await answers; the compiled runtime answers None while the
     task is still running. *)
  ; ("task_poll", VBuiltin ("task_poll", function
      | [VTask tid] ->
        (match Hashtbl.find_opt task_registry tid with
         | Some entry when entry.te_cancelled ->
           VCon ("Some", [VCon ("Err", [VString "cancelled"])])
         | Some ({ te_result = Some v; _ } as entry) ->
           entry.te_observed <- true;
           VCon ("Some", [VCon ("Ok", [v])])
         | Some { te_result = None; _ } -> VCon ("None", [])
         | None -> VCon ("Some", [VCon ("Err", [VString (Printf.sprintf "unknown task %d" tid)])]))
      | _ -> eval_error "task_poll: expected 1 argument (a Task)"))

  ; ("task_await_unwrap", VBuiltin ("task_await_unwrap", function
      | [VTask tid] ->
        (match Hashtbl.find_opt task_registry tid with
         | Some entry when entry.te_cancelled ->
           eval_error "task_await!: task %d was cancelled" tid
         | Some entry ->
           (match entry.te_result with
            | Some v -> entry.te_observed <- true; v
            | None -> eval_error "task_await!: task %d not completed" tid)
         | None -> eval_error "task_await!: unknown task %d" tid)
      | _ -> eval_error "task_await!: expected 1 argument (a Task)"))

  ; ("task_yield", VBuiltin ("task_yield", function
      | [] ->
        (* Voluntary yield — exhaust the budget so check_reductions raises Yield.
           When reduction counting is disabled this is a no-op. *)
        (match !reduction_ctx with
         | Some ctx ->
           ctx.March_scheduler.Scheduler.remaining <- 0;
           ignore (March_scheduler.Scheduler.tick ctx)
         | None -> ());
        VUnit
      | _ -> eval_error "task_yield: expected 0 arguments"))

  ; ("task_spawn_steal", VBuiltin ("task_spawn_steal", function
    | [VWorkPool; thunk] ->
      (* Cap(WorkPool) validated — spawn on the stealing pool.
         In Phase 1 (single-threaded), this is equivalent to task_spawn
         but validates the capability requirement. *)
      let tid = !next_task_id in
      next_task_id := tid + 1;
      let result = apply thunk [VInt 0] in
      let entry = make_task_entry tid (Some result) thunk in
      Hashtbl.add task_registry tid entry;
      VTask tid
    | [_; _] ->
      eval_error "task_spawn_steal: first argument must be a Cap(WorkPool)"
    | _ -> eval_error "task_spawn_steal: expected 2 arguments (pool, function)"))

  ; ("task_reductions", VBuiltin ("task_reductions", function
    | [] -> VInt !last_reduction_count
    | _ -> eval_error "task_reductions: expected 0 arguments"))

  ; ("pmap_threshold", VBuiltin ("pmap_threshold", function
    | [] -> VInt !pmap_threshold_value
    | _ -> eval_error "pmap_threshold: expected 0 arguments"))

  (* ── Phase 5B: cancellation token builtins ───────────────────────── *)

  ; ("task_cancel_token_new", VBuiltin ("task_cancel_token_new", function
      | [] -> VCancelToken (ref false)
      | _ -> eval_error "task_cancel_token_new: expected 0 arguments"))

  ; ("task_cancel", VBuiltin ("task_cancel", function
      | [VCancelToken r] -> r := true; VUnit
      | _ -> eval_error "task_cancel: expected 1 argument (a CancelToken)"))

  ; ("task_is_cancelled", VBuiltin ("task_is_cancelled", function
      | [VCancelToken r] -> VBool !r
      | _ -> eval_error "task_is_cancelled: expected 1 argument (a CancelToken)"))

  (* Spawn a task with an associated cancel token.
     In Phase 1 (interpreter): if the token is already cancelled, the task is
     not run and its await returns Err("cancelled").  Otherwise, the task runs
     eagerly as usual. *)
  ; ("task_spawn_with_cancel", VBuiltin ("task_spawn_with_cancel", function
      | [thunk; VCancelToken r] ->
        let tid = !next_task_id in
        next_task_id := tid + 1;
        if !r then begin
          (* Token already cancelled — skip execution, mark as cancelled. *)
          let entry = { (make_task_entry tid None thunk) with te_cancelled = true } in
          Hashtbl.add task_registry tid entry;
          VTask tid
        end else begin
          let result = apply thunk [VInt 0] in
          let entry = make_task_entry tid (Some result) thunk in
          Hashtbl.add task_registry tid entry;
          VTask tid
        end
      | _ -> eval_error "task_spawn_with_cancel: expected (thunk, CancelToken)"))

  (* Cancel a task by id (marks te_cancelled on the registry entry).  The
     task already ran (Phase 1), so this only affects later awaits, and only
     while no await or poll has answered its result (te_observed): a cancel
     after the program saw it complete does nothing, as compiled. *)
  ; ("task_cancel_by_id", VBuiltin ("task_cancel_by_id", function
      | [VTask tid] ->
        (match Hashtbl.find_opt task_registry tid with
         | Some entry when not entry.te_observed -> entry.te_cancelled <- true
         | _ -> ());
        VUnit
      | _ -> eval_error "task_cancel_by_id: expected 1 argument (a Task)"))

  ; ("get_work_pool", VWorkPool)
  (* Capability builtins.

     A capability is either the opaque sentinel [VUnit] — which is what every
     capability was before dictionaries existed, and still is unless something
     attaches one — or the DICTIONARY RECORD itself.  Representing a
     dictionaried capability AS its dictionary needs no new value constructor
     and mirrors the compiled representation exactly, where [Cap(X)] is a
     nullable pointer and [VUnit] is the null. *)
  (* mint_cap — the gated proof-cap mint.  Gating is a compile-time check.
     The minted proof capability is a NEW capability, and inheriting that capability's dictionary would give it operations
     belonging to something else. *)
  ; ("mint_cap", VBuiltin ("mint_cap", function
    | [] | [VUnit] -> VUnit
    | _ -> eval_error "mint_cap: expected no argument"))
  (* cap_impl: attach a dictionary.  The dictionary IS the capability's runtime
     value from here on; the capability argument carries no other content. *)
  ; ("cap_impl", VBuiltin ("cap_impl", function
    | [_cap; dict] -> dict
    | _ -> eval_error "cap_impl: expected 2 arguments"))
  (* cap_dict: read the dictionary back.  [None] — the sentinel case — is "no
     dictionary, use the ambient/default implementation", which keeps the read
     total and keeps the default path visible in the source. *)
  ; ("cap_dict", VBuiltin ("cap_dict", function
    | [VUnit] -> VCon ("None", [])
    | [dict]  -> VCon ("Some", [dict])
    | _ -> eval_error "cap_dict: expected 1 argument"))

  (* Signal.watch — register/remove a deferred OS-signal watcher.  [code] is
     the stable 0-4 signal code produced by stdlib/signal.march.  The handler
     runs later, from the scheduler drain (see [run_scheduler]); here we only
     record it and (lazily) install the OS handler.  Term/Int (0/1) already
     carry the shutdown handler from [run_module], so we only install/restore
     Hup/Usr1/Usr2 (>= 2) on watch/unwatch to leave their default disposition
     intact when unwatched. *)
  ; ("signal_watch", VBuiltin ("signal_watch", function
      | [VInt code; handler] when code >= 0 && code < 5 ->
        signal_watchers.(code) <- Some handler;
        signal_pending.(code)  <- false;
        signal_seen.(code)     <- false;
        if code >= 2 then
          Sys.set_signal (signal_os_of_code code) (Sys.Signal_handle handle_os_signal);
        VUnit
      | [VInt _; _] -> eval_error "signal_watch: signal code out of range (0-4)"
      | _ -> eval_error "signal_watch: expected (Int, handler)"))
  ; ("signal_unwatch", VBuiltin ("signal_unwatch", function
      | [VInt code] when code >= 0 && code < 5 ->
        signal_watchers.(code) <- None;
        signal_pending.(code)  <- false;
        signal_seen.(code)     <- false;
        if code >= 2 then
          Sys.set_signal (signal_os_of_code code) Sys.Signal_default;
        VUnit
      | [VInt _] -> eval_error "signal_unwatch: signal code out of range (0-4)"
      | _ -> eval_error "signal_unwatch: expected (Int)"))
  ; ("signal_raise_self", VBuiltin ("signal_raise_self", function
      | [VInt code] when code >= 0 && code < 5 ->
        Unix.kill (Unix.getpid ()) (signal_os_of_code code);
        VUnit
      | [VInt _] -> eval_error "signal_raise_self: signal code out of range (0-4)"
      | _ -> eval_error "signal_raise_self: expected (Int)"))

  (* Phase 5: task_spawn_link — spawn a task linked to an actor pid.
     If the linked actor crashes, the task is cancelled (or vice versa). *)
  (* App/Supervisor builtins *)
  ; ("worker", VBuiltin ("worker", function
      | [VCon (name, [])] ->
        VRecord [("actor", VString name); ("restart", VAtom "permanent")]
      | [VString name] ->
        VRecord [("actor", VString name); ("restart", VAtom "permanent")]
      (* Two-arg form: worker(Name, :restart_policy) or worker(Name, :registered_name).
         Restart policies (:permanent, :temporary, :transient) set the restart field.
         Any other atom is treated as a registered process name. *)
      | [VCon (name, []); VAtom arg] ->
        (match arg with
         | "permanent" | "temporary" | "transient" ->
           VRecord [("actor", VString name); ("restart", VAtom arg)]
         | atom_name ->
           VRecord [("actor", VString name); ("restart", VAtom "permanent");
                    ("name", VAtom atom_name)])
      | [VString name; VAtom arg] ->
        (match arg with
         | "permanent" | "temporary" | "transient" ->
           VRecord [("actor", VString name); ("restart", VAtom arg)]
         | atom_name ->
           VRecord [("actor", VString name); ("restart", VAtom "permanent");
                    ("name", VAtom atom_name)])
      (* Three-arg form: worker(Name, :policy, {name: :my_svc}) *)
      | [VCon (name, []); VAtom policy; VRecord opts] ->
        let base = [("actor", VString name); ("restart", VAtom policy)] in
        let with_name = match List.assoc_opt "name" opts with
          | Some (VAtom n) -> ("name", VAtom n) :: base
          | _ -> base in
        VRecord with_name
      | [VString name; VAtom policy; VRecord opts] ->
        let base = [("actor", VString name); ("restart", VAtom policy)] in
        let with_name = match List.assoc_opt "name" opts with
          | Some (VAtom n) -> ("name", VAtom n) :: base
          | _ -> base in
        VRecord with_name
      | _ -> eval_error "worker: expected an actor name, or (name, :policy), or (name, :policy, opts)"))

  ; ("Supervisor.spec", VBuiltin ("Supervisor.spec", function
      | [strategy; children] ->
        VRecord [("strategy", strategy); ("children", children)]
      | _ -> eval_error "Supervisor.spec: expected (strategy, children)"))

  ; ("App.stop", VBuiltin ("App.stop", function
      | [] | [VUnit] ->
        shutdown_requested := true;
        VUnit
      | _ -> eval_error "App.stop: expected no arguments"))


  (* Process registry: whereis returns Option(Pid); whereis_bang crashes if missing *)
  ; ("whereis", VBuiltin ("whereis", function
      | [VAtom name] ->
        (match Hashtbl.find_opt process_registry name with
         | Some pid when (match Hashtbl.find_opt actor_registry pid with
                          | Some inst -> inst.ai_alive
                          | None -> false) ->
           VCon ("Some", [VPid pid])
         | _ -> VCon ("None", []))
      | _ -> eval_error "whereis: expected atom argument"))

  ; ("App.whereis", VBuiltin ("App.whereis", function
      | [VAtom name] ->
        (match Hashtbl.find_opt process_registry name with
         | Some pid when (match Hashtbl.find_opt actor_registry pid with
                          | Some inst -> inst.ai_alive
                          | None -> false) ->
           VCon ("Some", [VPid pid])
         | _ -> VCon ("None", []))
      | _ -> eval_error "App.whereis: expected atom argument"))

  ; ("whereis_bang", VBuiltin ("whereis_bang", function
      | [VAtom name] ->
        (match Hashtbl.find_opt process_registry name with
         | Some pid when (match Hashtbl.find_opt actor_registry pid with
                          | Some inst -> inst.ai_alive
                          | None -> false) ->
           VPid pid
         | _ -> eval_error "whereis!: no alive process named :%s" name)
      | _ -> eval_error "whereis_bang: expected atom argument"))

  ; ("App.whereis_bang", VBuiltin ("App.whereis_bang", function
      | [VAtom name] ->
        (match Hashtbl.find_opt process_registry name with
         | Some pid when (match Hashtbl.find_opt actor_registry pid with
                          | Some inst -> inst.ai_alive
                          | None -> false) ->
           VPid pid
         | _ -> eval_error "whereis!: no alive process named :%s" name)
      | _ -> eval_error "App.whereis_bang: expected atom argument"))

  (* Dynamic supervisor: dynamic_supervisor(:name, :strategy) *)
  ; ("dynamic_supervisor", VBuiltin ("dynamic_supervisor", function
      | [VAtom name; strategy] ->
        let strat_str = match strategy with
          | VAtom s -> s | VCon (s, []) -> String.lowercase_ascii s | _ -> "one_for_one" in
        let vpid = !dyn_sup_next_vpid in
        dyn_sup_next_vpid := vpid - 1;
        let ds = { ds_name = name; ds_strategy = strat_str;
                   ds_max_restarts = 10; ds_window_secs = 60;
                   ds_vpid = vpid;
                   ds_children = []; ds_restart_count = [] } in
        Hashtbl.replace dyn_sup_registry name ds;
        Hashtbl.replace dyn_sup_vpid_map vpid name;
        VRecord [("type", VString "dynamic_supervisor"); ("name", VAtom name); ("vpid", VInt vpid)]
      | [VAtom name; strategy; VRecord opts] ->
        let strat_str = match strategy with
          | VAtom s -> s | VCon (s, []) -> String.lowercase_ascii s | _ -> "one_for_one" in
        let max_r = match List.assoc_opt "max_restarts" opts with
          | Some (VInt n) -> n | _ -> 10 in
        let window = match List.assoc_opt "within" opts with
          | Some (VInt n) -> n | _ -> 60 in
        let vpid = !dyn_sup_next_vpid in
        dyn_sup_next_vpid := vpid - 1;
        let ds = { ds_name = name; ds_strategy = strat_str;
                   ds_max_restarts = max_r; ds_window_secs = window;
                   ds_vpid = vpid;
                   ds_children = []; ds_restart_count = [] } in
        Hashtbl.replace dyn_sup_registry name ds;
        Hashtbl.replace dyn_sup_vpid_map vpid name;
        VRecord [("type", VString "dynamic_supervisor"); ("name", VAtom name); ("vpid", VInt vpid)]
      | _ -> eval_error "dynamic_supervisor: expected (name, strategy) or (name, strategy, opts)"))

  (* Supervisor.start_child(:sup_name, child_spec) : Result(Pid, String) *)
  ; ("Supervisor.start_child", VBuiltin ("Supervisor.start_child", function
      | [VAtom sup_name; VRecord spec_fields] ->
        (match Hashtbl.find_opt dyn_sup_registry sup_name with
         | None -> VCon ("Err", [VString ("no dynamic supervisor named :" ^ sup_name)])
         | Some ds ->
           let actor_name = match List.assoc_opt "actor" spec_fields with
             | Some (VString s) -> s
             | _ -> "" in
           let restart_pol = match List.assoc_opt "restart" spec_fields with
             | Some (VAtom s) -> s | _ -> "permanent" in
           if actor_name = "" then
             VCon ("Err", [VString "start_child: spec missing actor field"])
           else begin
             let new_pid = spawn_child_actor actor_name ds.ds_vpid in
             let entry = { dce_pid = new_pid; dce_actor_name = actor_name;
                           dce_restart = restart_pol } in
             ds.ds_children <- entry :: ds.ds_children;
             VCon ("Ok", [VInt new_pid])
           end)
      | _ -> eval_error "Supervisor.start_child: expected (atom, child_spec)"))

  (* Supervisor.stop_child(:sup_name, pid) : Result(Unit, String) *)
  ; ("Supervisor.stop_child", VBuiltin ("Supervisor.stop_child", function
      | [VAtom sup_name; VInt pid] ->
        (match Hashtbl.find_opt dyn_sup_registry sup_name with
         | None -> VCon ("Err", [VString ("no dynamic supervisor named :" ^ sup_name)])
         | Some ds ->
           (match List.find_opt (fun e -> e.dce_pid = pid) ds.ds_children with
            | None -> VCon ("Err", [VString "stop_child: pid not found"])
            | Some entry ->
              (* Detach from supervisor first to prevent restart *)
              (match Hashtbl.find_opt actor_registry entry.dce_pid with
               | Some inst -> inst.ai_supervisor <- None
               | None -> ());
              ds.ds_children <- List.filter (fun e -> e.dce_pid <> pid) ds.ds_children;
              crash_actor pid "stop_child";
              VCon ("Ok", [VUnit])))
      | _ -> eval_error "Supervisor.stop_child: expected (atom, pid)"))

  (* Supervisor.which_children(:sup_name) : List({pid, actor, restart}) *)
  ; ("Supervisor.which_children", VBuiltin ("Supervisor.which_children", function
      | [VAtom sup_name] ->
        (match Hashtbl.find_opt dyn_sup_registry sup_name with
         | None -> VCon ("Nil", [])
         | Some ds ->
           let make_rec e =
             VRecord [("pid",    VInt e.dce_pid);
                      ("actor",  VString e.dce_actor_name);
                      ("restart", VAtom e.dce_restart)] in
           List.fold_right
             (fun e acc -> VCon ("Cons", [make_rec e; acc]))
             ds.ds_children (VCon ("Nil", [])))
      | _ -> eval_error "Supervisor.which_children: expected (atom)"))

  (* Supervisor.count_children(:sup_name) : {active: Int, specs: Int} *)
  ; ("Supervisor.count_children", VBuiltin ("Supervisor.count_children", function
      | [VAtom sup_name] ->
        (match Hashtbl.find_opt dyn_sup_registry sup_name with
         | None -> VRecord [("active", VInt 0); ("specs", VInt 0)]
         | Some ds ->
           let total = List.length ds.ds_children in
           let active = List.length (List.filter (fun e ->
             match Hashtbl.find_opt actor_registry e.dce_pid with
             | Some inst -> inst.ai_alive | None -> false) ds.ds_children) in
           VRecord [("active", VInt active); ("specs", VInt total)])
      | _ -> eval_error "Supervisor.count_children: expected (atom)"))

  ; ("task_spawn_link", VBuiltin ("task_spawn_link", function
    | [thunk; VPid linked_pid] ->
      let tid = !next_task_id in
      next_task_id := tid + 1;
      (* Check if linked actor is still alive before running *)
      let linked_alive = match Hashtbl.find_opt actor_registry linked_pid with
        | Some inst -> inst.ai_alive
        | None -> false
      in
      if not linked_alive then begin
        (* Linked actor already dead — task fails immediately *)
        let entry = make_task_entry tid
                      (Some (VCon ("Err", [VString "linked actor dead"]))) thunk in
        Hashtbl.add task_registry tid entry;
        VTask tid
      end else begin
        (* Eagerly execute the thunk (Phase 1: single-threaded) *)
        let result =
          (try
             let v = apply thunk [VInt 0] in
             v
           with exn ->
             (* Task raised an exception: crash the linked actor *)
             (match Hashtbl.find_opt actor_registry linked_pid with
              | Some inst when inst.ai_alive ->
                crash_actor linked_pid
                  (Printf.sprintf "linked task raised: %s" (Printexc.to_string exn))
              | _ -> ());
             raise exn)
        in
        let entry = make_task_entry tid (Some result) thunk in
        Hashtbl.add task_registry tid entry;
        VTask tid
      end
    | _ -> eval_error "task_spawn_link: expected (thunk, Pid)"))
  ]

(** Run [thunk] (a zero-argument closure) while counting reductions.
    Returns [(result, reductions_consumed)].  The count is also stored in
    [last_reduction_count] so that the [task_reductions] builtin can read it. *)
let eval_with_reduction_tracking (thunk : value) : value * int =
  let ctx = March_scheduler.Scheduler.create_reduction_ctx () in
  reduction_ctx := Some ctx;
  let result = apply thunk [] in
  let consumed = March_scheduler.Scheduler.max_reductions - ctx.March_scheduler.Scheduler.remaining in
  reduction_ctx := None;
  last_reduction_count := consumed;
  (result, consumed)

(* =================================================================
   §12  App / Supervisor machinery
   ================================================================= *)

(** Convert a March list value (VCon Cons/Nil) to an OCaml list of values. *)
let rec march_list_to_list = function
  | VCon ("Nil", []) -> []
  | VCon ("Cons", [h; t]) -> h :: march_list_to_list t
  | v -> eval_error "march_list_to_list: expected list, got %s" (value_to_string v)

(** Send [Shutdown()] to [pid], run one scheduler pass to execute the handler
    if defined, then force-kill the actor regardless. *)
let shutdown_actor_pid (pid : int) : unit =
  match Hashtbl.find_opt actor_registry pid with
  | None -> ()
  | Some inst when not inst.ai_alive -> ()
  | Some inst ->
    (* Enqueue Shutdown() message *)
    Queue.push (VCon ("Shutdown", [])) inst.ai_mailbox;
    (* Process one message from this actor's mailbox (the Shutdown we just queued) *)
    if not (Queue.is_empty inst.ai_mailbox) then begin
      let msg = Queue.pop inst.ai_mailbox in
      let (msg_tag, msg_args) = match msg with
        | VCon (tag, args) -> (tag, args)
        | VAtom tag        -> (tag, [])
        | _                -> ("__drop__", [])
      in
      if msg_tag <> "__drop__" then begin
        match handler_for_msg inst.ai_name inst.ai_def.actor_handlers msg_tag with
        | None -> ()  (* No Shutdown handler: fall through to force-kill *)
        | Some handler ->
          if List.length handler.ah_params = List.length msg_args then begin
            let prev_pid = !current_pid in
            current_pid := Some pid;
            let param_bindings =
              List.map2 (fun p v -> (p.param_name.txt, v))
                handler.ah_params msg_args
            in
            let handler_env =
              [("state", inst.ai_state)] @ param_bindings
              @ [("self", VPid pid)] @ !(inst.ai_env_ref)
            in
            (match Eval_prim.oracle_actor pid (fun () ->
                     Eval_runtime.with_actor_authority inst.ai_authority
                       (fun () -> !eval_expr_hook handler_env handler.ah_body)) with
             | new_state -> inst.ai_state <- new_state
             | exception _ -> ());
            current_pid := prev_pid
          end
      end
    end;
    (* Force-kill the actor. Deliberately bypasses crash_actor (and so its
       Task 5 named_registry retire mirror too): this is process-teardown-
       only, called from graceful_shutdown as the app exits, with no
       watcher left to observe a stale name and no further named_registry
       lookups expected afterward — not an oversight. *)
    (match Hashtbl.find_opt actor_registry pid with
     | Some inst2 ->
       inst2.ai_terminal_reason <- Normal;
       inst2.ai_alive <- false
     | None -> ())

(** Graceful shutdown: stop all app-level children in reverse spawn order. *)
let graceful_shutdown () : unit =
  let pids_rev = List.rev !app_spawn_order in
  List.iter shutdown_actor_pid pids_rev;
  app_spawn_order := []

(** Spawn all children described in a supervisor spec record.
    Spec shape: { strategy = :one_for_one, children = [ChildSpec, ...] }
    ChildSpec shape: { actor = "Name", restart = :permanent }
    Records spawn order in [app_spawn_order]. *)
let spawn_from_spec (spec : value) : unit =
  match spec with
  | VRecord fields ->
    let children_val = match List.assoc_opt "children" fields with
      | Some v -> v
      | None -> eval_error "spawn_from_spec: spec missing 'children' field"
    in
    let children = march_list_to_list children_val in
    List.iter (fun child ->
      match child with
      | VRecord child_fields ->
        (* Dynamic supervisor specs are pre-registered; skip spawning an actor for them *)
        (match List.assoc_opt "type" child_fields with
         | Some (VString "dynamic_supervisor") -> ()
         | _ ->
           let actor_name = match List.assoc_opt "actor" child_fields with
             | Some (VString s) -> s
             | Some other -> eval_error "spawn_from_spec: actor field should be a string, got %s"
                               (value_to_string other)
             | None -> eval_error "spawn_from_spec: child spec missing 'actor' field"
           in
           (match Hashtbl.find_opt actor_defs_tbl actor_name with
            | None -> eval_error "spawn_from_spec: unknown actor '%s'" actor_name
            | Some (def, env_ref) ->
              let pid = !next_pid in
              next_pid := pid + 1;
              (* A `Supervisor.spec` child names its actor by string and
                 carries no init arguments: an actor whose init takes some
                 is reported by [eval_actor_init_state]'s arity check. *)
              let authority = !Eval_runtime.spawn_authority_hook def in
              let init_state =
                with_authority authority (fun () ->
                    eval_actor_init_state env_ref def actor_name []) in
              let inst = {
                ai_name = actor_name; ai_def = def; ai_env_ref = env_ref;
                ai_authority = authority;
                ai_init_args = [];
                ai_state = init_state; ai_alive = true;
                ai_terminal_reason = Normal;
                ai_monitors = []; ai_mailbox = Queue.create ();
                ai_draining = false; ai_self_stop = None; ai_blocked = false;
                ai_supervisor = None; ai_restart_count = []; ai_epoch = 0;
                ai_resources = []; ai_linear_values = [];
                ai_mbox_limit = 0; ai_mbox_policy = 0;
                 ai_slices = 0; ai_msgs_in = 0; ai_msgs_out = 0 } in
              Hashtbl.add actor_registry pid inst;
              Eval_runtime.start_supervised_children pid;
              app_spawn_order := !app_spawn_order @ [pid];
              (* Register named children in the process registry *)
              (match List.assoc_opt "name" child_fields with
               | Some (VAtom atom_name) ->
                 Hashtbl.replace process_registry atom_name pid;
                 Hashtbl.replace pid_to_registry_name pid atom_name
               | _ -> ())))
      | other -> eval_error "spawn_from_spec: expected child spec record, got %s"
                   (value_to_string other)
    ) children
  | other -> eval_error "spawn_from_spec: expected supervisor spec record, got %s"
               (value_to_string other)

(* =================================================================
   §13  Module evaluation
   ================================================================= *)

(** A mutable stub: lets us install a forward reference for a name and
    later fill it with the real closure. *)
type stub = { mutable sv : value }

(** Pass-1 forward-reference placeholder for fn [name] of the scope whose
    evolving environment is [scope_ref].

    A closure built while the scope is still being walked can capture this
    placeholder rather than the real fn: a nested module declared BEFORE
    [name] (its [inner_ref] starts from the parent env as it stood then), a
    nested module's actor or impl, two levels down, and so on. Those
    environments are never re-pointed at the parent's final env, so a
    placeholder that only raised made `mod Inner do fn g() do later() end end`
    followed by `fn later` die with "stub later called before initialisation"
    although it typechecks and runs compiled.

    So at call time the placeholder resolves [name] in the scope's CURRENT
    env and forwards to it. A genuine too-early call (a top-level `let` that
    runs [name] before its declaration) still finds this same placeholder
    there and raises exactly as before. *)
let forward_stub (scope_ref : (string * value) list ref) (name : string) : value =
  let stub_name = "<stub:" ^ name ^ ">" in
  VBuiltin (stub_name, fun args ->
      match List.assoc_opt name !scope_ref with
      | Some (VBuiltin (n, _)) when n = stub_name ->
        eval_error "stub %s called before initialisation" name
      | Some v -> apply v args
      | None -> eval_error "stub %s called before initialisation" name)

(** Ocap phase 4: the call of a fn with a `needs` clause runs in a frame of
    that clause (lib/tir/auth_rt.ml is the compiled twin, which frames only
    the clauses the static checker cannot discharge; the interpreter frames
    them all).  [call] is the fn's plain call; [env_ref] resolves
    [Authority.*] at call time.  The layer is parsed once per definition
    ([Authority.frame_layer]); entering is [Authority.enter_fn]; leaving
    restores the slot even when the body raises.  When this definition's
    layer is already on top (a self call) nothing is entered, so the call
    stays a tail call.  The entry [main] gets no frame: its clause is the
    launch request.  Any other fn named `main` (a nested module's, when it
    is not the entry) is framed like every fn, as compiled code frames it
    ([is_entry_main]).  The frame reports the fn's module-qualified source name, the
    name the compiled frame uses ([Lower_state.fn_needs]). *)
let framed_call (def : fn_def) (defn_prefix : string) (env_ref : env ref)
    (call : value list -> value) : value list -> value =
  if Option.is_some !Eval_prim.reduction_guard && List.mem "lemma" def.fn_attrs then
    fun _ -> raise (Eval_prim.Blocked_builtin "erased lemma")
  else match def.fn_needs with
  | Some (entries, _) when not (is_entry_main (defn_prefix ^ def.fn_name.txt)) ->
    let text, _ = March_ast.Cap_request.request_of_entries entries in
    let name = defn_prefix ^ def.fn_name.txt in
    let layer = lazy (apply (lookup "Authority.frame_layer" !env_ref)
                        [ VString name; VString text ]) in
    fun args ->
      let l = Lazy.force layer in
      (match !Eval_builtins.cap_slot with
       | VCon ("Cons", [ top; _ ]) when top == l -> call args
       | _ ->
         let saved = apply (lookup "Authority.enter_fn" !env_ref) [ l ] in
         Fun.protect ~finally:(fun () -> Eval_builtins.cap_slot := saved)
           (fun () -> call args))
  | _ -> call

(** Ocap phase 6: the grant frames ([grant_tag]) built this run, one per
    package (keyed by the package name as written, and its grant text, never
    by a mangled name), so the layer is physically the same value at every
    entry and [layer_in_force] can find it.  Cleared by [eval_module_env]. *)
let grant_frames : (string * string, value) Hashtbl.t = Hashtbl.create 4

(** The grant frame of [g], built on first use with the March
    [Authority.grant_layer] (the layer the compiled wrapper builds) and
    [Authority.enter_grant]. *)
let rec grant_frame_of (g : March_caps.Dep_grants.grant) (env : env) : value =
  grant_frame_named g.g_pkg g.g_text env

(** The grant frame labelled [label] (a package's name, or for a nested
    grant ["<B> (granted by <A>)"], as the compiled layer is labelled) with
    scope [text]. *)
and grant_frame_named (label : string) (text : string) (env : env) : value =
  let key = (label, text) in
  match Hashtbl.find_opt grant_frames key with
  | Some f -> f
  | None ->
    ensure_module_loaded "Authority";
    let layer =
      apply (lookup "Authority.grant_layer" env) [ VString label; VString text ] in
    let f = VCon (grant_tag, [ layer; lookup "Authority.enter_grant" env ]) in
    Hashtbl.replace grant_frames key f;
    if Option.is_none !foreign_guard_fn then
      foreign_guard_fn := Some (lookup "Authority.foreign_guard" env);
    f

(** The grant frame of the package [file] belongs to, if it is granted.
    With no grants this is [None] at once, touching nothing
    ([Dep_grants.package_of_file]); each file's package is looked up once. *)
let grant_frame_of_file (file : string) (env : env) : value option =
  match March_caps.Dep_grants.package_of_file file with
  | None -> None
  | Some g -> Some (grant_frame_of g env)

let () =
  edge_frame_hook :=
    fun (e : March_caps.Dep_grants.edge) env ->
      grant_frame_named
        (Printf.sprintf "%s (granted by %s)" e.March_caps.Dep_grants.e_pkg
           e.March_caps.Dep_grants.e_granter)
        e.March_caps.Dep_grants.e_text env

(** Run [k] inside the grant frame [frame]: the authority in force
    intersected with the grant ([Authority.enter_grant], which pushes the
    layer unless the same grant is already anywhere in the list), restored
    on leaving, even when [k] raises.  When the layer is already in force (a
    call inside the package) nothing is entered. *)
let enter_grant_around (frame : value) (k : unit -> value) : value =
  match frame with
  | VCon (_, [ layer; enter ]) ->
    if layer_in_force layer then k ()
    else begin
      let saved = apply enter [ layer ] in
      Fun.protect ~finally:(fun () -> Eval_builtins.cap_slot := saved) k
    end
  | _ -> k ()

let () = grant_enter_hook := enter_grant_around

(** The file that decides a fn's package: its declaration's span (for an
    impl method, the impl's: a derived method's own name span is a dummy or
    synthetic one), else its name's. *)
let fn_file (def : fn_def) (dsp : span) : string =
  if dsp.file = "" || dsp.file = March_ast.Ast.dummy_span.file then def.fn_name.span.file
  else dsp.file

(** Ocap phase 6 (decision 6; [Auth_rt.grants] is the compiled twin, which
    drops the frame where the checker proved it changes nothing): the call
    of a fn declared in a granted package's [file] runs inside the package's
    grant frame.  It wraps [framed_call], as the compiled grant wrapper wraps
    the `needs` frame.  The package is decided here, once per definition, so
    a fn outside every granted package (every fn, when there are no grants)
    is [call] itself: no per-call check, allocation or lookup.  The frame is
    built at the first call, when [Authority] is surely loaded. *)
let granted_call (file : string) (env_ref : env ref)
    (call : value list -> value) : value list -> value =
  let f =
    match March_caps.Dep_grants.package_of_file file with
    | None -> call
    | Some g ->
      let frame = lazy (grant_frame_of g !env_ref) in
      fun args -> enter_grant_around (Lazy.force frame) (fun () -> call args)
  in
  (* Nested grants: a fn of a package some nested grant limits is noted, so
     [edge_read] can tell a read of it in the granting package's code. *)
  (match March_caps.Dep_grants.edges () with
   | [] -> ()
   | es -> (
     match March_caps.Dep_grants.owner_of_file file with
     | Some r when List.exists (fun (e : March_caps.Dep_grants.edge) ->
         e.March_caps.Dep_grants.e_root = r) es ->
       edge_callees := (f, r) :: !edge_callees
     | _ -> ()));
  f

(** Evaluate a granted package's module-level code ([k]: a top-level let's
    initialiser, decision 9) inside its grant frame, with [init_grant] set so
    a function value it makes runs as one of the package's functions.  Code
    of a file in no granted package runs with [init_grant] cleared (a stdlib
    module loaded on demand from inside a granted initialiser is not the
    package's). *)
let with_module_grant (file : string) (env : env) (k : unit -> value) : value =
  let saved = !init_grant in
  match grant_frame_of_file file env with
  | None ->
    (match saved with
     | None -> k ()
     | Some _ ->
       init_grant := None;
       Fun.protect ~finally:(fun () -> init_grant := saved) k)
  | Some frame ->
    init_grant := Some frame;
    Fun.protect ~finally:(fun () -> init_grant := saved)
      (fun () -> enter_grant_around frame k)

(** Ocap phase 6: the actors declared in a granted package, by definition
    (physically: an app actor may share a package actor's name, and must not
    take its grant), with the env their grant frame is built from.  Cleared
    by [eval_module_env]. *)
let actor_grants : (actor_def * (March_caps.Dep_grants.grant * env)) list ref = ref []

let note_actor_grant (def : actor_def) (file : string) (env : env) : unit =
  match March_caps.Dep_grants.package_of_file file with
  | None -> ()
  | Some g -> actor_grants := (def, (g, env)) :: !actor_grants

(** The authority an actor of definition [def] is spawned under, for life:
    the spawner's, and for a granted package's actor that intersected with
    the grant.  Its init, every handler, `on_stop` and each restart run under
    it, which is what the compiled `_spawn` and handler wrappers give each of
    them (the spawner's authority with the grant entered on top, or as it is
    when the grant is already in force). *)
let spawn_authority (def : actor_def) : value =
  match List.assq_opt def !actor_grants with
  | None -> !Eval_builtins.cap_slot
  | Some (g, env) ->
    (match grant_frame_of g env with
     | VCon (_, [ layer; enter ]) when not (layer_in_force layer) ->
       let saved = apply enter [ layer ] in
       let a = !Eval_builtins.cap_slot in
       Eval_builtins.cap_slot := saved;
       a
     | _ -> !Eval_builtins.cap_slot)

let () = Eval_runtime.spawn_authority_hook := spawn_authority

(** Evaluate a single declaration, extending [env].
    Returns the updated environment. *)
let rec eval_decl (env : env) (d : decl) : env =
  match d with
  | DFn (def, dsp) ->
    (* Register doc string if present *)
    (match def.fn_doc with
     | Some s -> Hashtbl.replace doc_registry (current_doc_prefix () ^ def.fn_name.txt) s
     | None   -> ());
    let clause = match def.fn_clauses with
      | [c] -> c
      | _   -> eval_error "fn %s: expected exactly one clause after desugaring"
                  def.fn_name.txt
    in
    let params = clause_params clause in
    let arity = List.length params in
    (* Use a mutable env ref so the closure can call itself recursively.
       When [rec_closure] is invoked, [env_ref] already contains the
       function's own name, making self-recursion work in the REPL. *)
    let env_ref = ref env in
    let rec_name = Printf.sprintf "<rec:%s/%d>" def.fn_name.txt arity in
    (* Captured at THIS declaration's processing point (eager, module_stack
       correct here) — see [VClosure]'s doc comment. *)
    let defn_prefix = effective_module_prefix () in
    let call =
      granted_call (fn_file def dsp) env_ref @@
      framed_call def defn_prefix env_ref (fun args ->
        let call_env = !env_ref in
        let fn_v = VClosure (call_env, params, clause.fc_body, defn_prefix, None) in
        apply fn_v args) in
    (* The function a `~dl"..."` literal was moved to ([Desugar.dl_literal_call])
       is a constant: compute it at its first call and keep the value, as
       compiled code does ([Llvm_toplevel.once_fn]). *)
    let rec_closure = VBuiltin (rec_name, dl_once def arity call) in
    let env' = (def.fn_name.txt, rec_closure)
               :: List.remove_assoc def.fn_name.txt env in
    env_ref := env';
    env'

  | DLet (_, b, sp) ->
    let v =
      with_module_grant sp.file env (fun () ->
          in_module_init (fun () -> eval_expr env b.bind_expr)) in
    note_edge_let sp.file v;
    (match match_pattern v b.bind_pat with
     | Some bs -> bs @ env
     | None    -> eval_error "top-level let binding pattern failed")

  | DType (_, name, _, td, dsp) ->
    (* Populate ctor_type_tbl so dispatch can find the type from a constructor value. *)
    (match td with
     | TDVariant variants -> register_type_ctors ~decl_file:dsp.file name.txt variants
     | TDRecord fields ->
       (* Register record type by its field names for Json derive dispatch *)
       let field_names = List.map (fun (f : field) -> f.fld_name.txt) fields in
       let key = String.concat "," (List.sort String.compare field_names) in
       Hashtbl.replace record_type_tbl key name.txt
     | _ -> ());
    (* Also register in ffi_type_decl_tbl so the FFI marshal layer can look up
       field/ctor types for record and variant arguments. A `resource Foo`
       declaration desugars to TDVariant [] (see resource_decl in parser.mly);
       mark such names in ffi_resource_tbl so the marshal layer treats them as
       opaque handles instead of zero-case variants. *)
    (match td with
     | TDVariant [] -> Hashtbl.replace ffi_resource_tbl name.txt ()
     | TDVariant _ | TDRecord _ -> Hashtbl.replace ffi_type_decl_tbl name.txt td
     | _ -> ());
    env

  | DActor (_, name, def, asp) ->
    (* Register actor definition so spawn() can find it later.
       Also register under the qualified name (e.g. "ActorDemo.Counter") so
       that spawn(ActorDemo.Counter) works when the actor is defined inside a
       module — the desugar pass turns A.B into ECon("A.B") which becomes the
       actor_name used in ESpawn. *)
    let env_ref = ref env in
    note_actor_handlers name.txt def.actor_handlers;
    Hashtbl.replace actor_defs_tbl name.txt (def, env_ref);
    let qual = current_doc_prefix () ^ name.txt in
    if qual <> name.txt then
      Hashtbl.replace actor_defs_tbl qual (def, env_ref);
    note_actor_grant def asp.file env;
    env

  | DMod (name, _, decls, _) ->
    (* Evaluate nested module; bindings are prefixed with "ModName." *)
    module_stack := name.txt :: !module_stack;
    local_def_scopes := local_fn_names decls :: !local_def_scopes;
    (* Two-pass evaluation for inner decls so recursive/mutual fns work *)
    let inner_ref = ref env in
    (* One scan per module, not per fn: does the env already bind any name
       under this module's path (a same-named stdlib module evaluated
       earlier)?  Only then can a desugar-qualified sibling call reach the
       other module's fn (see the rebind below). *)
    let path_prebound =
      let pre = current_doc_prefix () in
      pre <> "" && List.exists (fun (k, _) -> String.starts_with ~prefix:pre k) env in
    List.iter (function
      | DFn (def, _) ->
        let stub = forward_stub inner_ref def.fn_name.txt in
        inner_ref := (def.fn_name.txt, stub) :: !inner_ref
      | _ -> ()
    ) decls;
    let rec eval_mod_decls ds e =
      match ds with
      | [] -> e
      | DFn (def, dsp) :: rest ->
        (match def.fn_doc with
         | Some s -> Hashtbl.replace doc_registry (current_doc_prefix () ^ def.fn_name.txt) s
         | None   -> ());
        let clause = match def.fn_clauses with
          | [c] -> c
          | _   -> eval_error "fn %s: expected one clause after desugaring"
                       def.fn_name.txt
        in
        let params = clause_params clause in
        let arity = List.length params in
        let rec_name = Printf.sprintf "<rec:%s/%d>" def.fn_name.txt arity in
        (* Captured here (module_stack is correctly ["name.txt"; …] at this
           point in the walk) — see [VClosure]'s doc comment. *)
        let defn_prefix = effective_module_prefix () in
        let rec_closure = VBuiltin (rec_name, dl_once def arity (
          granted_call (fn_file def dsp) inner_ref @@
          framed_call def defn_prefix inner_ref (fun args ->
            let call_env = !inner_ref in
            let fn_v = VClosure (call_env, params, clause.fc_body, defn_prefix, None) in
            apply fn_v args))) in
        let parse_rec_arity n =
          match String.rindex_opt n '/' with
          | None -> None
          | Some i ->
            (try Some (int_of_string (String.sub n (i+1) (String.length n - i - 2)))
             with _ -> None)
        in
        let combined =
          match List.assoc_opt def.fn_name.txt e with
          | Some (VMultiarity variants) ->
            VMultiarity ((arity, rec_closure) :: List.remove_assoc arity variants)
          | Some (VBuiltin (n, _) as prev) when parse_rec_arity n <> None ->
            let prev_arity = Option.get (parse_rec_arity n) in
            VMultiarity [(arity, rec_closure); (prev_arity, prev)]
          | _ -> rec_closure
        in
        let e' = (def.fn_name.txt, combined)
                   :: List.remove_assoc def.fn_name.txt e in
        (* Default-arg base-name reconstruction for a NESTED-module member:
           a mangled `foo$N` also registers under the base name `foo` as a
           VMultiarity so a reduced-arity call `Inner.foo(x)` dispatches by
           arity — mirrors the same reconstruction [make_recursive_env] does
           for top-level default-arg fns. Without this, nested default-arg fns
           are callable compiled (TIR _default_dispatch) but not interpreted. *)
        let e'' =
          match String.rindex_opt def.fn_name.txt '$' with
          | Some dollar_pos when dollar_pos > 0 ->
            let base = String.sub def.fn_name.txt 0 dollar_pos in
            let suffix = String.sub def.fn_name.txt (dollar_pos + 1)
                           (String.length def.fn_name.txt - dollar_pos - 1) in
            (match int_of_string_opt suffix with
             | Some _ ->
               let existing = match List.assoc_opt base e' with
                 | Some (VMultiarity vs) -> vs
                 | _ -> [] in
               let base_v = VMultiarity
                 ((arity, rec_closure) :: List.remove_assoc arity existing) in
               (base, base_v) :: List.remove_assoc base e'
             | None -> e')
          | _ -> e'
        in
        (* Desugar qualifies a bare call to a sibling fn with the module's
           path ([Desugar.qualify_module_refs]: `sum_int` inside an entry
           `mod List` becomes `List.sum_int`), and [lookup] reads the lexical
           env before the module registry.  When the env already binds that
           qualified name -- a stdlib module of the same name, evaluated
           earlier -- the sibling call reached the OTHER module's fn.  Bind
           the qualified name to this module's own fn as well, so it wins
           inside the module exactly as the bare name does.
           specs/progress/2026-11-10-user-stdlib-name-collisions.md *)
        let e'' =
          let q = current_doc_prefix () ^ def.fn_name.txt in
          if path_prebound && q <> def.fn_name.txt && List.mem_assoc q e'' then
            (q, combined) :: List.remove_assoc q e''
          else e''
        in
        inner_ref := e'';
        eval_mod_decls rest e''
      | d :: rest ->
        let e' = eval_decl e d in
        inner_ref := e';
        eval_mod_decls rest e'
    in
    let mod_env =
      (* Pop our frame if the body raises (a module-level `let` that fails,
         say): a caller that recovers in-process -- the REPL, the refinement
         witness harness, the test drivers -- would otherwise evaluate
         everything after it under this module's stale prefix. *)
      try eval_mod_decls decls !inner_ref
      with e ->
        module_stack := List.tl !module_stack;
        local_def_scopes := List.tl !local_def_scopes;
        raise e
    in
    local_def_scopes := List.tl !local_def_scopes;
    (* An actor declared in this module was registered with the env as it
       stood at ITS declaration -- pass-1 stubs for every fn declared after
       it -- and nothing re-pointed it, so a handler calling such a fn died
       with "stub X called before initialisation" (NodeQueue's Writer never
       ran interpreted; its tests passed against the Vault counters alone).
       Re-point every actor of this module at the module's final env. *)
    List.iter (function
        | DActor (_, aname, _, _) ->
          (match Hashtbl.find_opt actor_defs_tbl aname.txt with
           | Some (_, r) -> r := mod_env
           | None -> ())
        | _ -> ()) decls;
    note_unimportable (current_doc_prefix ()) decls mod_env;
    module_stack := List.tl !module_stack;
    (* Collect names actually defined by this module's declarations
       (DFn, DLet top bindings, nested DMod names).  We only expose
       these under the qualified prefix, not inherited outer bindings. *)
    let rec declared_names acc = function
      | [] -> acc
      | DFn (def, _) :: rest ->
        let nm = def.fn_name.txt in
        let acc = nm :: acc in
        (* A mangled default-arg decl `foo$N` also exposes its base name `foo`
           so the reconstructed `Inner.foo` VMultiarity (bound in the module
           env above) is prefixed/exported for a reduced-arity call. *)
        let acc =
          match String.rindex_opt nm '$' with
          | Some i when i > 0 &&
                        (match int_of_string_opt
                                 (String.sub nm (i + 1) (String.length nm - i - 1))
                         with Some _ -> true | None -> false) ->
            String.sub nm 0 i :: acc
          | _ -> acc
        in
        declared_names acc rest
      | DLet (_, b, _) :: rest ->
        let rec pat_names a = function
          | PatVar n -> n.txt :: a
          | PatTuple (ps, _) -> List.fold_left pat_names a ps
          | PatCon (_, ps) -> List.fold_left pat_names a ps
          | _ -> a
        in
        declared_names (pat_names acc b.bind_pat) rest
      | DMod (n, _, _, _) :: rest -> declared_names (n.txt :: acc) rest
      | DExtern (edef, _) :: rest ->
        let names = List.map (fun (ef : extern_fn) -> ef.ef_name.txt) edef.ext_fns in
        declared_names (names @ acc) rest
      | _ :: rest -> declared_names acc rest
    in
    let own_names = declared_names [] decls in
    (* Also export keys like "B.f" when "B" is a declared sub-module *)
    (* [k] is an own name, or an own name, a dot and at least one more
       character.  A set lookup per dot of [k]: [mod_env] still holds every
       binding inherited from the enclosing scope, and comparing each one
       against every own name was most of a REPL session's start-up and of
       the refinement witness's environment build. *)
    let own_set = Hashtbl.create (2 * List.length own_names + 1) in
    List.iter (fun n -> Hashtbl.replace own_set n ()) own_names;
    let is_own_key k =
      Hashtbl.mem own_set k
      ||
      let len = String.length k in
      let rec at i =
        i < len - 1
        && ((String.unsafe_get k i = '.' && Hashtbl.mem own_set (String.sub k 0 i)) || at (i + 1))
      in
      at 0
    in
    let prefixed_raw = List.filter_map (fun (k, v) ->
        if is_own_key k
        then Some (name.txt ^ "." ^ k, v)
        else None
      ) mod_env in
    (* Deduplicate: mod_env is an assoc list with most-recently-bound entries
       first, so inherited outer bindings that share a name with a module-local
       fn appear after the module-local one.  Keep only the first occurrence of
       each key so that e.g. "MyNet.connect" maps to MyNet's own closure, not
       the outer module's "connect" that leaked in via inner_ref. *)
    let seen_keys = Hashtbl.create 8 in
    let prefixed = List.filter_map (fun (k, v) ->
        if Hashtbl.mem seen_keys k then None
        else begin Hashtbl.replace seen_keys k (); Some (k, v) end
      ) prefixed_raw in
    (* Register in the global module registry so that cross-module
       qualified lookups (EField) can find these bindings at call time
       even if the referencing module was evaluated before this one. *)
    List.iter (fun (k, v) -> Hashtbl.replace module_registry k v) prefixed;
    (* A general-interface method dispatcher bound by an `impl` inside this
       module (see the DImpl arm) is also exposed BARE to the enclosing
       scope: interface methods are resolved by the argument's type, not by
       the module the impl sits in, so `speak(NA.mk())` in the parent must
       reach `impl Speak(NA.Thing)`.  Compiled code already resolves it that
       way; without this the interpreter died "unbound variable: speak".
       Never displaces a different outer binding of the same name. *)
    let is_dispatcher_tag n =
      String.length n > 10 && String.sub n 0 10 = "$dispatch$"
    in
    let bare_dispatchers = List.filter_map (fun (k, v) ->
        match v with
        | VBuiltin (tag, _) when is_dispatcher_tag tag && not (String.contains k '.') ->
          (match List.assoc_opt k env with
           | None -> Some (k, v)
           | Some _ -> None)
        | _ -> None) mod_env
    in
    let seen_bare = Hashtbl.create 4 in
    let bare_dispatchers = List.filter (fun (k, _) ->
        if Hashtbl.mem seen_bare k then false
        else (Hashtbl.replace seen_bare k (); true)) bare_dispatchers
    in
    prefixed @ bare_dispatchers @ env

  | DImpl (idef, sp) ->
    (* Evaluate each impl method so they become callable at runtime.
       Default methods injected by the desugar pass have fc_params=[] and a
       lambda body; evaluate the body directly and bind the resulting value.
       Phase 6b: also populate impl_tbl so the `own` builtin can resolve drop fns. *)
    let type_name = match idef.impl_ty with
      | TyCon (n, _) -> n.txt
      | TyVar n      -> n.txt
      | _            -> ""
    in
    (* Declaring-module-qualified identity for [iface_method_tbl] ONLY, when
       [type_name]'s short name collides (see [type_collision_set]) — e.g.
       "NA.Thing" vs "NB.Thing" so each same-short-name type's general-interface
       impl gets its own dispatch-table slot instead of overwriting the
       other's (Hashtbl.replace on a shared bare key). [impl_tbl] below keeps
       using bare [type_name] unchanged (see [ctor_qualified_type_tbl]'s doc
       comment for why qualifying it in place would be unsafe there). *)
    let dispatch_type_name =
      match (if !module_stack = [] then entry_shadow_identity type_name sp.file else None) with
      | Some id -> id   (* the entry module's own `type Option`'s impl *)
      | None ->
        if type_name <> "" && is_colliding_type_name type_name
        then current_doc_prefix () ^ type_name
        else type_name
    in
    let is_json_iface = is_json_iface_name idef.impl_iface.txt in
    (* ocap phase 6: an impl method written in a granted package runs under
       the grant, as its compiled twin is wrapped ([Auth_rt.grants] tags an
       impl method by the file its code is written in,
       [Dep_grants.impl_method_file]: the impl's, or for an interface default
       body the impl inherits, the interface's).  The plain closures below
       carry the grant frame in place of an authority; a method that goes
       through [DFn] gets [granted_call] there.  [None] (no grant) keeps
       them as they were. *)
    List.fold_left (fun env ((mname : name), fn_def) ->
        let method_file =
          March_caps.Dep_grants.impl_method_file ~impl_file:sp.file mname.span in
        let impl_grant = grant_frame_of_file method_file env in
        (* The span [DFn] decides the package by ([fn_file]). *)
        let method_sp = if String.equal method_file sp.file then sp else mname.span in
        (* Type-dispatched methods (show/eq/compare/hash) use a
           non-self-referential closure so recursive calls inside the body go
           through the builtin dispatch (impl_tbl), not back to this impl. *)
        let is_dispatched =
          is_type_dispatched_method idef.impl_iface.txt mname.txt
        in
        (* General (non-type-dispatched-builtin, non-JSON) interface: same
           self-recursion hazard as show/eq/compare/hash above, but the
           dispatch route is the ad-hoc per-(iface,method) [iface_method_tbl]
           dispatcher below rather than a baked-in builtin. A compositional
           impl body (e.g. `MyEq(Wrap(a)) when MyEq(a)`'s `eq` calling `eq` on
           the unwrapped value) must re-dispatch by the runtime type of THAT
           call's arguments, not recurse back into this impl — so its closure
           must be built non-self-referentially too, over an environment
           where [mname.txt] is bound to the dispatcher. The dispatcher is
           created here (idempotently — reused if a prior impl of this method
           already built one) rather than only in the env-threading step
           below, so this works regardless of impl declaration order: a
           closure built while processing the FIRST impl of a method must
           already see the dispatcher, not just closures built afterward. *)
        let is_general_iface =
          (not (is_type_dispatched_iface idef.impl_iface.txt)) && not is_json_iface
        in
        let disp_tag = "$dispatch$" ^ idef.impl_iface.txt ^ "$" ^ mname.txt in
        let disp =
          if not is_general_iface then None
          else
            match List.assoc_opt mname.txt env with
            | Some (VBuiltin (n, _) as d) when n = disp_tag -> Some d
            | _ ->
              Some (dispatcher_of idef.impl_iface.txt mname.txt)
        in
        let env_for_body = match disp with
          | Some d -> (mname.txt, d) :: List.remove_assoc mname.txt env
          | None -> env
        in
        let new_env = match fn_def.fn_clauses with
          | [{ fc_params = []; fc_body; _ }] ->
            let v = match impl_grant with
              | None -> eval_expr env fc_body
              | Some _ ->
                (* A default method's body is evaluated now, at load: it is
                   the package's module-level code, so it runs inside the
                   grant frame, and the lambda it yields carries the frame. *)
                with_module_grant method_file env (fun () ->
                    in_module_init (fun () -> eval_expr env fc_body))
            in
            (mname.txt, v) :: env
          | _ when is_dispatched ->
            (* Plain closure: method name in body → builtin dispatch, not self. *)
            let clause = List.hd fn_def.fn_clauses in
            let params = clause_params clause in
            let clo = VClosure (env, params, clause.fc_body, effective_module_prefix (), impl_grant) in
            (mname.txt, clo) :: env
          | _ when is_general_iface ->
            (* Plain closure over [env_for_body]: method name in body →
               dispatcher, not self (see comment above). *)
            let clause = List.hd fn_def.fn_clauses in
            let params = clause_params clause in
            let clo = VClosure (env_for_body, params, clause.fc_body, effective_module_prefix (), impl_grant) in
            (mname.txt, clo) :: env
          | _ ->
            eval_decl env (DFn (fn_def, method_sp))
        in
        (* Phase 6b: register in impl_tbl for own() resolution, and also
           register under "InterfaceName.MethodName" in module_registry so
           that fully-qualified interface calls like "Conduit.Storage.checkpoint_get"
           can be resolved via the lookup fallback (which strips module prefixes). *)
        if type_name <> "" then begin
          match List.assoc_opt mname.txt new_env with
          | Some fn_val ->
            (* For a type-dispatched interface, only its single dispatch method
               may claim the shared (iface, type) key; extra methods (e.g. Eq's
               default `neq`) must not clobber it, or builtin dispatch invokes
               the wrong method and recurses forever (neq → eq → neq). *)
            (* A colliding type's Show/Eq/Ord/Hash impl also claims its
               qualified slot, which [find_impl_for] reads first: the bare
               slot is shared by every same-short-name type, last writer
               wins. *)
            if is_dispatched && dispatch_type_name <> type_name then
              Hashtbl.replace impl_tbl (idef.impl_iface.txt, dispatch_type_name) fn_val;
            if (not (is_type_dispatched_iface idef.impl_iface.txt)) || is_dispatched then begin
              let key = (idef.impl_iface.txt, type_name) in
              (* The bare slot IS the qualified slot of a colliding type
                 declared at the entry level (empty module prefix): a nested
                 same-short-name type must not take it over. *)
              if dispatch_type_name = type_name then begin
                Hashtbl.replace bare_slot_exact key ();
                Hashtbl.replace impl_tbl key fn_val
              end else if not (Hashtbl.mem bare_slot_exact key) then
                Hashtbl.replace impl_tbl key fn_val
            end;
            (* A Json codec of a same-short-name type also claims its
               qualified slot, which the `to_json` builtin consults first via
               [dispatch_type_name_of_value]: the bare slot above is
               last-writer-wins across the colliding modules. *)
            if is_json_iface && dispatch_type_name <> type_name then
              Hashtbl.replace impl_tbl (idef.impl_iface.txt, dispatch_type_name) fn_val;
            (* General (non-builtin, non-Json) interface methods also go in the
               per-method dispatch table so a call routes by the first arg's
               runtime type, not the last-bound name (fixes multi-impl dispatch,
               e.g. Speak(Dog) + Speak(Cat), and — via [dispatch_type_name] —
               Speak(NA.Thing) + Speak(NB.Thing)). *)
            if not (is_type_dispatched_iface idef.impl_iface.txt) && not is_json_iface then
              Hashtbl.replace iface_method_tbl
                (idef.impl_iface.txt, mname.txt, dispatch_type_name) fn_val;
            let iface_qualified = idef.impl_iface.txt ^ "." ^ mname.txt in
            (* `Show.show` and its three siblings are the type-directed
               builtin (Eval_builtins.qualified_iface_methods), not this one
               impl: the slot is shared by every impl of the interface. *)
            let reg_val =
              if is_dispatched then
                (match List.assoc_opt iface_qualified Eval_builtins.base_env with
                 | Some dispatcher -> dispatcher
                 | None -> fn_val)
              else fn_val
            in
            Hashtbl.replace module_registry iface_qualified reg_val
          | None -> ()
        end;
        (* For Json derive: to_json only registers in impl_tbl (so the
           builtin dispatcher can route by value type); from_json binds in
           env (since we can't dispatch on the target type from a JsonValue).
           For type-dispatched methods (show/eq/compare/hash) the builtin
           dispatches through impl_tbl, so binding the bare name in the env
           would shadow the builtin and break dispatch when 2+ impls exist. *)
        if (is_json_iface && mname.txt = "to_json") || is_dispatched then env
        else if is_json_iface then new_env  (* from_json &c.: name-bound (dispatch is on return type) *)
        else if is_type_dispatched_iface idef.impl_iface.txt then new_env
          (* A NON-dispatch method (e.g. a user `interface Eq`'s default `neq`)
             of a builtin-named interface: bind the concrete method by name. *)
        else
          (* General interface method: bind the TYPE-DISPATCHER (computed
             above — routes by arg0's runtime type via iface_method_tbl)
             instead of the concrete method, so 2+ impls dispatch by type
             rather than last-binding-wins. [disp] is reused as-is (not
             recreated) when a prior impl already bound this exact dispatcher. *)
          match disp with
          | Some d -> (mname.txt, d) :: List.remove_assoc mname.txt env
          | None -> env  (* unreachable: is_general_iface is true on this branch *)
      ) env idef.impl_methods

  | DProtocol (name, pdef, _sp) ->
    (* Register the protocol roles so MPST.new can create the right endpoints. *)
    let rec collect_roles acc = function
      | [] -> acc
      | ProtoMsg (s, r, _, _) :: rest ->
        collect_roles (s.txt :: r.txt :: acc) rest
      | ProtoLoop (steps, _) :: rest ->
        collect_roles (collect_roles acc steps) rest
      | ProtoChoice (ch, branches) :: rest ->
        let branch_roles = List.concat_map (fun (_, steps) ->
            collect_roles [] steps) branches in
        collect_roles (ch.txt :: branch_roles @ acc) rest
      | ProtoStop _ :: rest -> collect_roles acc rest
      | ProtoMayCrash _ :: rest | ProtoRoleNeeds _ :: rest -> collect_roles acc rest
      | ProtoCrashOr (inner, crash, _) :: rest -> collect_roles acc (inner :: crash @ rest)
    in
    let roles = List.sort_uniq String.compare
        (collect_roles [] pdef.proto_steps) in
    Hashtbl.replace protocol_roles_tbl name.txt roles;
    env

  | DSig _ | DInterface _ | DNeeds _ | DProofCap _ | DTransitions _ | DOpts _ -> env

  | DAlwaysLinearType (_, _, name, _, td, dsp) ->
    (* Treat like DType at runtime — register constructors/records for dispatch. *)
    (match td with
     | TDVariant variants -> register_type_ctors ~decl_file:dsp.file name.txt variants
     | TDRecord fields ->
       let field_names = List.map (fun (f : field) -> f.fld_name.txt) fields in
       let key = String.concat "," (List.sort String.compare field_names) in
       Hashtbl.replace record_type_tbl key name.txt
     | _ -> ());
    (* resource Foo desugars to TDVariant []; see comment at ffi_resource_tbl.
       always_linear types can't currently arise from `resource` declarations
       (resource_decl only produces DType), but handle it the same way as the
       other two registration sites for defense in depth. *)
    (match td with
     | TDVariant [] -> Hashtbl.replace ffi_resource_tbl name.txt ()
     | TDVariant _ | TDRecord _ -> Hashtbl.replace ffi_type_decl_tbl name.txt td
     | _ -> ());
    env

  | DExtern (edef, _sp) ->
    (* Bind each extern function name to a VForeign stub carrying its signature
       (param types + return type) for interpreter-side marshalling. *)
    List.fold_left (fun env' (ef : extern_fn) ->
      let sym = match ef.ef_symbol with
        | Some s -> s
        | None   -> edef.ext_lib_name ^ "_" ^ ef.ef_name.txt in
      let param_tys = List.map snd ef.ef_params in
      let stub = VForeign (edef.ext_lib_name, sym, ef.ef_raises, param_tys, ef.ef_ret_ty) in
      (ef.ef_name.txt, stub) :: env'
    ) env edef.ext_fns

  | DDeriving _ ->
    (* DDeriving is expanded to DImpl blocks by the desugar pass; skip here. *)
    env

  | DSatisfy _ ->
    (* DSatisfy is expanded to DImpl blocks by the desugar pass; skip here. *)
    env

  | DApp _ ->
    (* DApp is desugared to DFn(__app_init__) before eval; reaching here is a bug. *)
    env

  | DTest _ | DSetup _ | DSetupAll _ | DDescribe _ ->
    (* DTest/DSetup/DSetupAll/DDescribe are not run during normal module eval.
       They are collected and run by [run_tests]. *)
    env

  | DUse (ud, sp) ->
    let prefix = String.concat "." (List.map (fun (n : name) -> n.txt) ud.use_path) ^ "." in
    (match ud.use_sel with
     | UseSingle ->
       (* A dotted `use A.B` makes `B.member` mean `A.B.member`, as the
          typechecker binds it (its [UseSingle] re-export): exactly
          `alias A.B as B`.  Without it a top-level `mod A.B` in its own file
          was "unbound variable: B.f" here while the typechecker passed it.
          A single-segment `use A` needs nothing. *)
       (match List.rev ud.use_path with
        | last :: _ :: _ ->
          eval_decl env (DAlias ({ alias_path = ud.use_path; alias_name = last }, sp))
        | _ -> env)
     | UseAll ->
       let plen = String.length prefix in
       let additions = List.filter_map (fun (k, v) ->
           if String.length k > plen && String.sub k 0 plen = prefix then
             let short = String.sub k plen (String.length k - plen) in
             if defined_locally short || not (importable sp k v) then None
             else Some (short, v)
           else None) env in
       additions @ env
     | UseNames names ->
       List.fold_left (fun env n ->
           match List.assoc_opt (prefix ^ n.txt) env with
           | Some v -> (n.txt, v) :: env
           | None -> env) env names
     | UseExcept excluded ->
       let excl_set = List.map (fun (n : name) -> n.txt) excluded in
       let plen = String.length prefix in
       let additions = List.filter_map (fun (k, v) ->
           if String.length k > plen && String.sub k 0 plen = prefix then
             let short = String.sub k plen (String.length k - plen) in
             if List.mem short excl_set || defined_locally short
                || not (importable sp k v) then None
             else Some (short, v)
           else None) env in
       additions @ env)

  | DAlias (ad, _) ->
    let mod_name    = String.concat "." (List.map (fun (n : name) -> n.txt) ad.alias_path) in
    let orig_prefix = mod_name ^ "." in
    let short_prefix = ad.alias_name.txt ^ "." in
    let plen = String.length orig_prefix in
    (* Ensure the target module is loaded so its entries are in module_registry. *)
    ensure_module_loaded mod_name;
    (* Collect aliases from the lexical env… *)
    let env_additions = List.filter_map (fun (k, v) ->
        if String.length k > plen && String.sub k 0 plen = orig_prefix then
          Some (short_prefix ^ String.sub k plen (String.length k - plen), v)
        else None) env in
    (* …and from module_registry (stdlib modules loaded on demand live there). *)
    let reg_additions = Hashtbl.fold (fun k v acc ->
        if String.length k > plen && String.sub k 0 plen = orig_prefix then
          (short_prefix ^ String.sub k plen (String.length k - plen), v) :: acc
        else acc) module_registry [] in
    (* Register the alias entries so on-demand variable lookup finds them too. *)
    List.iter (fun (k, v) -> Hashtbl.replace module_registry k v) reg_additions;
    (env_additions @ reg_additions) @ env

(** The source file of a top-level declaration, [None] for one with no real
    file (a stdlib [DMod]'s dummy span, a string-parsed fixture's [""]). *)
let top_level_decl_file (d : decl) : string option =
  let decl_span = function
    | DFn (_, sp) | DLet (_, _, sp) | DType (_, _, _, _, sp) | DActor (_, _, _, sp)
    | DProtocol (_, _, sp) | DMod (_, _, _, sp) | DSig (_, _, sp)
    | DInterface (_, sp) | DImpl (_, sp) | DExtern (_, sp) | DUse (_, sp)
    | DAlias (_, sp) | DNeeds (_, sp) | DProofCap (_, _, sp) | DOpts (_, sp)
    | DAlwaysLinearType (_, _, _, _, _, sp) | DTransitions (_, _, sp) | DApp (_, sp)
    | DDeriving (_, _, sp) | DSatisfy (_, _, sp) | DTest (_, sp)
    | DDescribe (_, _, sp) | DSetup (_, sp) | DSetupAll (_, sp) -> sp
  in
  let f = (decl_span d).file in
  if f = "" || f = March_ast.Ast.dummy_span.file then None else Some f

(** Split a top-level declaration list into maximal runs of consecutive
    declarations from the same source file.

    The interpreted pipeline hands [eval_module_env] ONE flat list:
    prelude.march's declarations (unwrapped into bare top-level decls, see
    [check_no_prelude_collision] in bin/toolchain.ml) followed by the entry
    module's own (also unwrapped). If every top-level function closed over the
    one program-wide environment, a prelude body's bare free reference (e.g.
    [println]'s internal [show]) would resolve to an entry-module function of
    the same name — even a [pfn] — which the compiled backend never does
    (it resolves [show] by type). Evaluating each file's run against its own
    scope keeps a stdlib function's free names in its own module scope.

    A declaration with no real source file (a stdlib [DMod]'s dummy span, a
    string-parsed fixture's [""]) joins the current run, so a single-file
    module is exactly one run and behaves as before. *)
let top_level_file_runs (decls : decl list) : decl list list =
  let file_of = top_level_decl_file in
  let flush cur runs = if cur = [] then runs else List.rev cur :: runs in
  let rec go cur cur_file runs = function
    | [] -> List.rev (flush cur runs)
    | d :: rest ->
      (match file_of d, cur_file with
       | Some f, Some g when f <> g -> go [d] (Some f) (flush cur runs) rest
       | Some f, None -> go (d :: cur) (Some f) runs rest
       | _ -> go (d :: cur) cur_file runs rest)
  in
  go [] None [] decls

(** A declaration typed at the REPL prompt.  A prompt `let` is not
    module-level code: it runs with the authority of the person at the
    terminal (design §21), so a function value it makes captures that
    authority, as one made in `main`'s body does.  A module's own top-level
    lets (a preloaded or `:load`ed file) go through [eval_decl] and capture
    nothing. *)
let eval_prompt_decl (env : env) (d : decl) : env =
  match d with
  | DLet (_, b, _) ->
    let v = eval_expr env b.bind_expr in
    (match match_pattern v b.bind_pat with
     | Some bs -> bs @ env
     | None    -> eval_error "top-level let binding pattern failed")
  | _ -> eval_decl env d

(* Ocap phase 4: a program launch.  [Authority.launch_init(text, scoped)]
   sets the launch authority (or, for an unscoped request with MARCH_GRANT
   unset, returns at once); a malformed or too-wide MARCH_GRANT exits 2 from
   inside it.  The authority state is reset first: each launch is a fresh
   program, and the interpreter's run_eval suite and `march test` over
   several files run many in one process.  Fails closed: an [env] that holds
   the [Authority] module but no [launch_init] is an internal error.  The one
   genuine no-stdlib case, an [env] with no [Authority] at all (an in-process
   unit test evaluating a bare module, or a REPL started without the
   stdlib), has nothing to call and is skipped. *)
let launch_authority (env : env) ((text, scoped) : string * bool) : unit =
  match List.assoc_opt "Authority.launch_init" env with
  | Some f ->
    Eval_builtins.reset_cap_authority ();
    ignore (apply f [ VString text; VBool scoped ])
  | None ->
    if List.exists (fun (k, _) -> String.starts_with ~prefix:"Authority." k) env then
      failwith "internal error: the stdlib is loaded but Authority.launch_init is not \
                bound, so the program cannot set its launch authority"

(** The public functions of a module's declarations and of its public nested
    modules', as paths below it: ["bump"], ["Inner.up"]. *)
let rec public_fn_paths (prefix : string) (decls : decl list) : string list =
  List.concat_map (function
      | DFn (def, _) when def.fn_vis = Public ->
        let name = prefix ^ def.fn_name.txt in
        (* `add$1`, one arity of a fn with default arguments, is also called by
           its base name. *)
        (match String.rindex_opt name '$' with
         | Some i when i > 0 -> [ name; String.sub name 0 i ]
         | _ -> [ name ])
      | DExtern (edef, _) ->
        List.map (fun (ef : extern_fn) -> prefix ^ ef.ef_name.txt) edef.ext_fns
      | DMod (n, Public, inner, _) -> public_fn_paths (prefix ^ n.txt ^ ".") inner
      | _ -> []) decls

(** A value for each public function of the modules in [decls], under its
    qualified name, that finds the function in [module_registry] when it is
    called.  Modules that use each other are evaluated one after the other, and
    the first one's `import B` or `alias B as C` binds these: `B`'s functions
    do not exist yet.  Bound below everything else, so a module's own exports
    take their place once it is evaluated. *)
let forward_module_fns (decls : decl list) : env =
  List.concat_map (function
      | DMod (n, Public, inner, _) ->
        List.map (fun path ->
            let qname = n.txt ^ "." ^ path in
            (qname, VBuiltin ("<forward:" ^ qname ^ ">", fun args ->
                 match Hashtbl.find_opt module_registry qname with
                 | Some v -> apply v args
                 | None -> eval_error "`%s` is called before module `%s` is initialised"
                             qname n.txt)))
          (public_fn_paths "" inner)
      | _ -> []) decls

(** The dispatcher of each method of the general interfaces in [decls], under
    its bare name.  A module may call a method whose first `impl`, which binds
    it, is evaluated later: the entry module's always is.  Left out for a name
    that a builtin has. *)
let interface_dispatchers (decls : decl list) : env =
  let rec go acc = function
    | DInterface (idef, _)
      when not (is_type_dispatched_iface idef.iface_name.txt
                || is_json_iface_name idef.iface_name.txt) ->
      List.fold_left (fun acc (m : method_decl) ->
          let n = m.md_name.txt in
          if List.mem_assoc n acc || List.mem_assoc n base_env
             || List.mem_assoc n task_builtins then acc
          else (n, dispatcher_of idef.iface_name.txt n) :: acc) acc idef.iface_methods
    | DMod (_, _, inner, _) -> List.fold_left go acc inner
    | _ -> acc in
  List.fold_left go [] decls

(** The modules of [decls] that a module before them imports or aliases. *)
let imported_before_evaluated (decls : decl list) : decl list =
  let rec paths acc = function
    | DUse (ud, _) -> String.concat "." (List.map (fun (n : name) -> n.txt) ud.use_path) :: acc
    | DAlias (ad, _) ->
      String.concat "." (List.map (fun (n : name) -> n.txt) ad.alias_path) :: acc
    | DMod (_, _, inner, _) -> List.fold_left paths acc inner
    | _ -> acc in
  let _, found =
    List.fold_left (fun (imported, found) d ->
        match d with
        | DMod (n, _, _, _) ->
          let named p = p = n.txt || String.starts_with ~prefix:(n.txt ^ ".") p in
          (paths imported d, if List.exists named imported then d :: found else found)
        | _ -> (imported, found)) ([], []) decls in
  found

(** Evaluate modules that use each other (a REPL load).  A module-level `let`
    may call a function of a module that is not evaluated yet, so a module that
    stops is evaluated again after the others, as long as one more succeeds. *)
let eval_module_group (env : env) (decls : decl list) : env =
  let rec pass env = function
    | [] -> env
    | pending ->
      let env', stopped =
        List.fold_left (fun (env, stopped) d ->
            match eval_decl env d with
            | env -> (env, stopped)
            | exception (Eval_error _ as e) -> (env, (d, e) :: stopped))
          (env, []) pending in
      if List.length stopped = List.length pending then raise (snd (List.hd stopped))
      else pass env' (List.rev_map fst stopped) in
  let methods =
    List.filter (fun (n, _) -> not (List.mem_assoc n env)) (interface_dispatchers decls) in
  pass (forward_module_fns (imported_before_evaluated decls) @ methods @ env) decls

(** The entry module's public functions ([public_fn_paths]).  [] when the
    module has no source file (a string-parsed fixture), where its declarations
    cannot be told from the prelude's. *)
let entry_public_fns (m : module_) : string list =
  let file = m.mod_name.span.file in
  (* A module's file is the first one found in it (the loader's wrapper has
     none).  One without any was generated from the entry's declarations. *)
  let rec file_of d = match top_level_decl_file d, d with
    | (Some _ as f), _ -> f
    | None, DMod (_, _, inner, _) -> List.find_map file_of inner
    | None, _ -> None in
  if file = "" || file = March_ast.Ast.dummy_span.file then []
  else
    public_fn_paths "" (List.filter (fun d ->
        match file_of d with
        | Some f -> f = file || f.[0] = '<'
        | None -> true) m.mod_decls)

let eval_module_env ?launch (m : module_) : env =
  (* The launch happens as soon as [Authority] is defined: right after the
     stdlib's `mod Authority` is evaluated (stdlib/authority.march, second in
     the stdlib manifest), so before every later stdlib, MARCH_LIB_PATH and
     entry-file top-level let; only prelude.march's constants run earlier.
     The stdlib and library modules share one source-file run, so this is
     done at that declaration, not between runs. *)
  let pending = ref launch in
  (* Reset global actor and task state for this module run *)
  closure_prefix_override := None;
  module_stack := [];
  Hashtbl.clear module_registry;
  Hashtbl.reset restrict_layers;
  entry_main_name :=
    Option.map (fun (name, _, _) -> name) (March_ast.Cap_request.entry_main m);
  Hashtbl.clear actor_defs_tbl;
  actor_grants := [];
  Hashtbl.clear grant_frames;
  edge_callees := [];
  edge_let_values := [];
  foreign_guard_fn := None;
  init_grant := None;
  Hashtbl.clear actor_registry;
  Hashtbl.clear named_registry;
  Hashtbl.clear reg_names_pending;
  pending_timers := [];
  next_pid := 0;
  dropped_messages_count := 0;
  Hashtbl.clear task_registry;
  next_task_id := 0;
  Hashtbl.clear dyn_sup_registry;
  Hashtbl.clear dyn_sup_vpid_map;
  dyn_sup_next_vpid := (-1);
  (* Pre-register builtin constructor → type mappings so Show/impl dispatch works *)
  Hashtbl.reset impl_tbl;
  Hashtbl.reset iface_method_tbl;
  Hashtbl.reset ctor_type_tbl;
  Hashtbl.reset ctor_qualified_type_tbl;
  Hashtbl.reset ambiguous_ctor_tags;
  Hashtbl.reset ctor_arity_tbl;
  Hashtbl.reset bare_slot_exact;
  List.iter (fun (ctor, ty) -> Hashtbl.replace ctor_type_tbl ctor ty)
    [ "Ok", "Result"; "Err", "Result"
    ; "Some", "Option"; "None", "Option"
    ; "Cons", "List";  "Nil",  "List" ];
  (* Same-short-name type collision set (see [type_collision_set]'s doc
     comment): computed ONCE per run, from the full AST, before any DType/
     DImpl below is evaluated — [is_colliding_type_name]/[register_type_ctors]
     consult it as they go. Also resets it, so a later test run in the same
     process (all run_eval tests share this one OCaml process) never sees a
     stale collision entry left over from an unrelated earlier module. *)
  entry_module_name := m.mod_name.txt;
  compute_type_collision_set m.mod_decls;

  (* Pass 1: stubs.  Installed per source-file run (see
     [top_level_file_runs]) right before that run's pass 2, onto a ref cell
     shared by the run's closures, so that closures created in pass 2 see
     the run's final environment at call time. *)
  let install_stubs scope_ref (decls : decl list) (env : env) : env =
    List.fold_left (fun env -> function
      | DFn (def, _) ->
        (* Placeholder that will be overwritten in pass 2; forwards to the
           real binding in [scope_ref] once it exists (see [forward_stub]). *)
        (def.fn_name.txt, forward_stub scope_ref def.fn_name.txt) :: env
      | _ -> env) env decls
  in

  (* The entry module's top-level `let`s that ran before its turn, with what
     they bind: see [entry_early]. *)
  let early_done : (decl * env) list ref = ref [] in
  let in_early = ref false in

  (* Pass 2: evaluate declarations in order, building up real closures.
     Each closure closes over [env_ref], which by the time any function
     is *called* will hold the full environment. *)
  let rec make_recursive_env env_ref decls env =
    match decls with
    | [] -> env
    | DFn (def, dsp) :: rest ->
      (match def.fn_doc with
       | Some s -> Hashtbl.replace doc_registry (current_doc_prefix () ^ def.fn_name.txt) s
       | None   -> ());
      let clause = match def.fn_clauses with
        | [c] -> c
        | _   -> eval_error "fn %s: expected one clause after desugaring"
                     def.fn_name.txt
      in
      let params = clause_params clause in
      (* The closure environment is the ref itself; we use a trick:
         build a closure that looks up in [env_ref] at call time. *)
      let arity = List.length params in
      (* Encode arity in the name so we can recover it when combining arities *)
      let rec_name = Printf.sprintf "<rec:%s/%d>" def.fn_name.txt arity in
      let defn_prefix = effective_module_prefix () in
      let rec_closure = VBuiltin (rec_name, dl_once def arity (
        granted_call (fn_file def dsp) env_ref @@
        framed_call def defn_prefix env_ref (fun args ->
          let call_env = !env_ref in
          let fn_v = VClosure (call_env, params, clause.fc_body, defn_prefix, None) in
          apply fn_v args))) in
      (* Support default-arg overloading: if a same-named fn already has a real
         closure (VMultiarity or a previous single-arity VBuiltin), combine into
         VMultiarity so both arities are callable. *)
      let parse_rec_arity n =
        (* "<rec:greet/1>" → Some 1 *)
        match String.rindex_opt n '/' with
        | None -> None
        | Some i ->
          (try Some (int_of_string (String.sub n (i+1) (String.length n - i - 2)))
           with _ -> None)
      in
      let combined =
        match List.assoc_opt def.fn_name.txt env with
        | Some (VMultiarity variants) ->
          VMultiarity ((arity, rec_closure) :: List.remove_assoc arity variants)
        | Some (VBuiltin (n, _) as prev) when parse_rec_arity n <> None ->
          let prev_arity = Option.get (parse_rec_arity n) in
          VMultiarity [(arity, rec_closure); (prev_arity, prev)]
        | _ -> rec_closure
      in
      let env' = (def.fn_name.txt, combined)
                 :: List.remove_assoc def.fn_name.txt env in
      (* If this is a mangled default-arg function (foo$N), also register
         under the base name (foo) as a VMultiarity so that callers using
         the original name can dispatch by arity (e.g. call_fn env "greet"). *)
      let env'' =
        let name = def.fn_name.txt in
        match String.rindex_opt name '$' with
        | Some dollar_pos when dollar_pos > 0 ->
          let base = String.sub name 0 dollar_pos in
          let suffix = String.sub name (dollar_pos + 1) (String.length name - dollar_pos - 1) in
          (match int_of_string_opt suffix with
           | Some _ ->
             let existing_variants = match List.assoc_opt base env' with
               | Some (VMultiarity vs) -> vs
               | Some (VBuiltin (n, _) as prev) when parse_rec_arity n <> None ->
                 [(Option.get (parse_rec_arity n), prev)]
               | _ -> []
             in
             let base_combined = VMultiarity
               ((arity, rec_closure) :: List.remove_assoc arity existing_variants) in
             (base, base_combined) :: List.remove_assoc base env'
           | None -> env')
        | _ -> env'
      in
      env_ref := env'';
      make_recursive_env env_ref rest env''

    | (DLet _ as d) :: rest when List.mem_assq d !early_done ->
      let env' = List.assq d !early_done @ env in
      env_ref := env';
      make_recursive_env env_ref rest env'

    | (DLet (_, b, sp) as d) :: rest ->
      let v =
        with_module_grant sp.file env (fun () ->
            in_module_init (fun () -> eval_expr env b.bind_expr)) in
      note_edge_let sp.file v;
      let bs = match match_pattern v b.bind_pat with
        | Some bs -> bs
        | None    -> eval_error "top-level let pattern failed"
      in
      if !in_early then early_done := (d, bs) :: !early_done;
      let env' = bs @ env in
      env_ref := env';
      make_recursive_env env_ref rest env'

    | DActor (_, name, def, asp) :: rest ->
      (* Register actor with the shared env_ref so handlers can call module fns.
         Also register qualified name for spawn(Mod.Actor) support. *)
      note_actor_handlers name.txt def.actor_handlers;
      Hashtbl.replace actor_defs_tbl name.txt (def, env_ref);
      let qual = current_doc_prefix () ^ name.txt in
      if qual <> name.txt then
        Hashtbl.replace actor_defs_tbl qual (def, env_ref);
      note_actor_grant def asp.file env;
      make_recursive_env env_ref rest env

    | DMod (mname, _, _, _) as d :: rest ->
      (* Evaluate nested module via eval_decl (which handles module_stack push/pop
         and exposes prefixed bindings). Docs inside nested modules are registered
         as a side effect of eval_decl recursing into the module body. *)
      let env' = eval_decl env d in
      env_ref := env';
      (match !pending with
       | Some req when mname.txt = "Authority" && !module_stack = [] ->
         pending := None;
         launch_authority env' req
       | _ -> ());
      make_recursive_env env_ref rest env'

    | DImpl _ as d :: rest ->
      (* Delegate to eval_decl's DImpl arm rather than duplicating its
         dispatch-construction logic here: this case used to carry its own
         byte-for-byte copy of that logic (keyed on [acc_env] instead of
         [env]), and the two copies silently diverged — a fix for
         self-recursive general-interface dispatch (compositional impls like
         `MyEq(Wrap(a)) when MyEq(a)` whose `eq` calls `eq` on the unwrapped
         value) landed in [eval_decl]'s copy but not this one, since a
         source file's single top-level `mod X do ... end` is unwrapped by
         the parser so its decls are processed HERE, not via [eval_decl]'s
         own DMod recursion. Delegating removes the duplicate outright. *)
      let env' = eval_decl env d in
      env_ref := env';
      make_recursive_env env_ref rest env'

    | (DUse _ | DAlias _) as d :: rest ->
      let env' = eval_decl env d in
      env_ref := env';
      make_recursive_env env_ref rest env'

    | DType (_, name, _, td, dsp) :: rest ->
      (* Populate ctor_type_tbl and record_type_tbl for dispatch *)
      (match td with
       | TDVariant variants -> register_type_ctors ~decl_file:dsp.file name.txt variants
       | TDRecord fields ->
         let field_names = List.map (fun (f : field) -> f.fld_name.txt) fields in
         let key = String.concat "," (List.sort String.compare field_names) in
         Hashtbl.replace record_type_tbl key name.txt
       | _ -> ());
      (* resource Foo desugars to TDVariant []; see comment at ffi_resource_tbl. *)
      (match td with
       | TDVariant [] -> Hashtbl.replace ffi_resource_tbl name.txt ()
       | TDVariant _ | TDRecord _ -> Hashtbl.replace ffi_type_decl_tbl name.txt td
       | _ -> ());
      make_recursive_env env_ref rest env

    | DProtocol _ as d :: rest ->
      ignore (eval_decl env d);
      make_recursive_env env_ref rest env

    | DExtern _ as d :: rest ->
      let env' = eval_decl env d in
      env_ref := env';
      make_recursive_env env_ref rest env'

    | _ :: rest -> make_recursive_env env_ref rest env
  in

  (* Each source-file run closes over its OWN final environment: an earlier
     run (prelude.march, unwrapped into this same flat list ahead of the entry
     module) never sees a later run's top-level bindings, while a later run
     sees everything before it. *)
  scope_tails := [];
  let runs = top_level_file_runs m.mod_decls in
  (* A module from another file may call the entry module `App`'s functions as
     `App.f`, or import them, like any other module's.  The entry's own
     declarations are bound bare and evaluated last, so every `App.f` is bound
     from the start to a value that finds `f` in the entry's scope when it is
     called. *)
  let is_entry_run run =
    List.exists (fun d -> top_level_decl_file d = Some m.mod_name.span.file) run in
  let current_scope = ref (ref []) and entry_scope = ref None in
  (* A library's module-level `let` can call the entry before the entry's turn.
     The entry's declarations are then evaluated on what has been evaluated so
     far, one by one: one that needs a module that is not ready yet is left
     out.  A `let` that ran here does not run again ([early_done]). *)
  let early = ref None in   (* (the scope it was made on, the entry's scope) *)
  let entry_early () : env =
    let base = !(!current_scope) in
    match !early with
    | Some (made_on, r) when made_on == base -> !r
    | _ ->
    let decls = List.concat (List.filter is_entry_run runs) in
    let r = ref base in
    early := Some (base, r);
    let saved_stack = !module_stack and saved_override = !closure_prefix_override
    and saved_early = !in_early in
    module_stack := []; closure_prefix_override := None; in_early := true;
    Fun.protect ~finally:(fun () ->
        module_stack := saved_stack; closure_prefix_override := saved_override;
        in_early := saved_early)
      (fun () ->
         r := install_stubs r decls !r;
         List.iter (function
             | (DFn _ | DLet _ | DUse _ | DAlias _ | DExtern _ | DType _ | DImpl _) as d ->
               (try ignore (make_recursive_env r [ d ] !r) with Eval_error _ -> ())
             | _ -> ()) decls;
         !r)
  in
  let entry_forwards =
    List.map (fun path ->
        let qname = m.mod_name.txt ^ "." ^ path in
        let target () =
          let in_scope = match !entry_scope with
            | Some scope -> List.assoc_opt path !scope
            | None -> None in
          match in_scope with
          | Some v -> v
          | None ->
            match Hashtbl.find_opt module_registry path with
            | Some v when String.contains path '.' -> v
            | _ ->
              match List.assoc_opt path (entry_early ()) with
              | Some v -> v
              | None -> eval_error "`%s` is called before module `%s` is initialised"
                          qname m.mod_name.txt in
        (qname, VBuiltin ("<entry:" ^ qname ^ ">", fun args -> apply (target ()) args)))
      (entry_public_fns m)
  in
  let library_forwards = forward_module_fns (imported_before_evaluated m.mod_decls) in
  let run_envs, final_env =
    List.fold_left (fun (acc, env) run ->
        let scope_ref = ref env in
        scope_ref := install_stubs scope_ref run env;
        current_scope := scope_ref;
        if is_entry_run run then entry_scope := Some scope_ref;
        local_def_scopes := local_fn_names run :: !local_def_scopes;
        let run_env =
          Fun.protect ~finally:(fun () -> local_def_scopes := List.tl !local_def_scopes)
            (fun () -> make_recursive_env scope_ref run !scope_ref) in
        scope_ref := run_env;
        (run_env :: acc, run_env))
      ([], entry_forwards @ library_forwards @ interface_dispatchers m.mod_decls
           @ task_builtins @ base_env) runs
  in
  (* Never launched: no [Authority] was defined (or [launch_authority]
     fails closed on a half-defined one). *)
  (match !pending with
   | Some req -> launch_authority final_env req
   | None -> ());
  install_global_tail final_env;
  install_scope_tails
    (match run_envs with _last :: earlier -> earlier | [] -> []);
  final_env

(** Call an optional hook stored as [Some(fn)] / [None] in a VCon. *)
let call_hook_opt (v_opt : value option) : unit =
  match v_opt with
  | Some (VCon ("Some", [hook_fn])) -> ignore (apply hook_fn [])
  | _ -> ()

(** Evaluate a list of declarations (typically a DMod from a stdlib file)
    into the current module_registry WITHOUT resetting global state.
    Used by the on-demand module_loader callback. *)
let eval_stdlib_decls (decls : decl list) : unit =
  let base = task_builtins @ base_env in
  let env_ref = ref base in
  let rec go ds env =
    match ds with
    | [] -> env
    | DMod (name, _, inner_decls, _) :: rest ->
      module_stack := name.txt :: !module_stack;
      let inner_ref = ref env in
      List.iter (function
        | DFn (def, _) ->
          let stub = forward_stub inner_ref def.fn_name.txt in
          inner_ref := (def.fn_name.txt, stub) :: !inner_ref
        | _ -> ()
      ) inner_decls;
      let rec eval_inner ds' e =
        match ds' with
        | [] -> e
        | DFn (def, dsp) :: r ->
          let clause = match def.fn_clauses with
            | [c] -> c
            | _   -> eval_error "fn %s: expected one clause" def.fn_name.txt
          in
          let params = clause_params clause in
          let defn_prefix = effective_module_prefix () in
          let rec_clo = VBuiltin ("<rec:" ^ def.fn_name.txt ^ ">",
            dl_once def (List.length params) (
            granted_call (fn_file def dsp) inner_ref @@
            framed_call def defn_prefix inner_ref (fun args ->
              let call_env = !inner_ref in
              let fn_v = VClosure (call_env, params, clause.fc_body, defn_prefix, None) in
              apply fn_v args))) in
          let e' = (def.fn_name.txt, rec_clo) :: List.remove_assoc def.fn_name.txt e in
          inner_ref := e';
          eval_inner r e'
        | d :: r ->
          let e' = eval_decl e d in
          inner_ref := e';
          eval_inner r e'
      in
      let mod_env =
        try eval_inner inner_decls !inner_ref
        with e ->
          module_stack := (match !module_stack with _ :: tl -> tl | [] -> []);
          raise e
      in
      module_stack := (match !module_stack with _ :: tl -> tl | [] -> []);
      let rec declared_names acc = function
        | [] -> acc
        | DFn (def, _) :: r -> declared_names (def.fn_name.txt :: acc) r
        | DLet (_, b, _) :: r ->
          let rec pn a = function PatVar n -> n.txt :: a | PatTuple (ps, _) -> List.fold_left pn a ps | PatCon (_, ps) -> List.fold_left pn a ps | _ -> a in
          declared_names (pn acc b.bind_pat) r
        | DMod (n, _, _, _) :: r -> declared_names (n.txt :: acc) r
        | DExtern (edef, _) :: r ->
          declared_names (List.map (fun (ef : extern_fn) -> ef.ef_name.txt) edef.ext_fns @ acc) r
        | _ :: r -> declared_names acc r
      in
      let own_names = declared_names [] inner_decls in
      let is_own_key k =
        List.exists (fun n ->
          k = n || (String.length k > String.length n + 1 &&
                    String.sub k 0 (String.length n + 1) = n ^ ".")) own_names in
      let prefixed = List.filter_map (fun (k, v) ->
        if is_own_key k then Some (name.txt ^ "." ^ k, v) else None) mod_env in
      List.iter (fun (k, v) -> Hashtbl.replace module_registry k v) prefixed;
      let env' = prefixed @ env in
      env_ref := env';
      go rest env'
    | d :: rest ->
      let env' = eval_decl env d in
      env_ref := env';
      go rest env'
  in
  ignore (go decls !env_ref)

(** Bind `let* p = e` at a REPL prompt.

    There is no continuation at a prompt, so this cannot be the ordinary
    [ELetStar] expansion.  Instead it runs the value's OWN `flat_map` with a
    callback that captures the first value it is handed and then returns the
    original monadic value, which is well-typed as the callback's `M(b)`
    result for any `M` without needing a generic `pure` the language does not
    have.  `flat_map`'s result is discarded -- only the captured payload
    matters.

    Semantics, chosen to match `let?`'s prompt behaviour: bind the FIRST value
    yielded.  For `Option`/`Result` there is at most one, so this is exactly
    "unwrap".  For a multi-value monad like `List` the callback runs once per
    element and the first wins, which is the reading `let* x = [1,2,3]` most
    naturally suggests.  A value that yields NOTHING (`None`, `Err`, `[]`)
    binds nothing and is reported rather than silently succeeding.

    Returns [Ok bindings] or [Error message]. *)
let letstar_repl_bind (env : env) (p : pattern) (e : expr)
    : ((string * value) list, string) result =
  let v = eval_expr env e in
  (* [type_name_of_value] reads [ctor_type_tbl], which is populated by
     [register_variant_ctors] from a March-source [DType].  Option/Result/List
     are BUILTIN types with no such declaration, so in a REPL session they
     resolve to [None] and `let* x = Some(1)` would report "cannot determine
     the type" for the three types a user is most likely to try first.  Map
     their constructors directly -- the same builtin triple already spelled
     out for the collision seed above.  A user-defined type needs none of
     this: its DType registers its ctors normally. *)
  let builtin_ctor_type = function
    | "Some" | "None" -> Some "Option"
    | "Ok"   | "Err"  -> Some "Result"
    | "Cons" | "Nil"  -> Some "List"
    | _ -> None
  in
  let head_opt =
    match type_name_of_value v with
    | Some t -> Some t
    | None -> (match v with VCon (tag, _) -> builtin_ctor_type tag | _ -> None)
  in
  match head_opt with
  | None ->
    Error (Printf.sprintf "let*: cannot determine the type of %s"
             (value_to_string v))
  | Some head_name ->
    let flat_map_name = head_name ^ ".flat_map" in
    (match (try Some (lookup flat_map_name env) with _ -> None) with
     | None ->
       Error (Printf.sprintf
                "let* needs `%s`, but it doesn't exist" flat_map_name)
     | Some flat_map_fn ->
       let captured = ref None in
       let k = VBuiltin ("$letstar_repl_k", function
           | [x] ->
             (match !captured with None -> captured := Some x | Some _ -> ());
             v
           | args ->
             eval_error "let* continuation: expected 1 argument, got %d"
               (List.length args))
       in
       ignore (apply flat_map_fn [v; k]);
       (match !captured with
        | None ->
          Error (Printf.sprintf
                   "let*: %s yielded no value to bind"
                   (value_to_string v))
        | Some x ->
          (match match_pattern x p with
           | Some bs -> Ok bs
           | None ->
             Error (Printf.sprintf
                      "let* pattern did not match the value %s"
                      (value_to_string x)))))

(** Run the module: evaluate it, then call [main()] or drive the [app] lifecycle. *)
let run_module (m : module_) : unit =
  (* Reset global app state for fresh run *)
  app_spawn_order   := [];
  shutdown_requested := false;
  (* Reset Signal.watch state for a fresh run. *)
  Array.fill signal_watchers 0 5 None;
  Array.fill signal_pending  0 5 false;
  Array.fill signal_seen     0 5 false;
  let env = eval_module_env ~launch:(March_ast.Cap_request.launch_request m) m in
  (* Install SIGTERM/SIGINT handlers: graceful shutdown by default, or (once a
     Signal.watch watcher is registered) deferred dispatch with a
     second-delivery shutdown escape hatch. *)
  Sys.set_signal Sys.sigterm (Sys.Signal_handle handle_os_signal);
  Sys.set_signal Sys.sigint  (Sys.Signal_handle handle_os_signal);
  match List.assoc_opt "__app_init__" env with
  | Some init_fn ->
    (* App entry point: evaluate app body to get { spec, on_start, on_stop }.
       The whole lifecycle consumes SIGTERM/SIGINT gracefully (step 4). *)
    Eval_prim.with_shutdown_consumer (fun () ->
    let app_record = apply init_fn [] in
    let spec = match app_record with
      | VRecord fields ->
        (match List.assoc_opt "spec" fields with
         | Some v -> v
         | None -> app_record)
      | _ -> app_record
    in
    let on_start_opt = match app_record with
      | VRecord fields -> List.assoc_opt "on_start" fields
      | _ -> None
    in
    let on_stop_opt = match app_record with
      | VRecord fields -> List.assoc_opt "on_stop" fields
      | _ -> None
    in
    (* 1. Spawn supervision tree *)
    spawn_from_spec spec;
    (* 2. Call on_start hook (after tree is up) *)
    call_hook_opt on_start_opt;
    (* 3. Run scheduler until drained or shutdown requested *)
    run_scheduler ();
    (* 4. Graceful shutdown: reverse-order Shutdown() to each child *)
    if not (List.is_empty !app_spawn_order) then
      graceful_shutdown ();
    (* 5. Call on_stop hook (after tree is down) *)
    call_hook_opt on_stop_opt)
  | None ->
    (* The entry: a top-level `main`, else the last nested module's
       (`App.main`), the rule every compiled backend applies
       ([March_ast.Cap_request.entry_main]). *)
    let entry = March_ast.Cap_request.entry_main m in
    match (match entry with
           | Some (name, _, _) -> List.assoc_opt name env
           | None -> None) with
    | None   -> ()
    | Some v ->
      (* [main] takes no parameters: [Desugar.check_main_signature] and
         [Typecheck_retire] reject any (the `Cap`-parameter form was
         removed after 0.8), as the compiled entry requires. *)
      let _ = apply v [] in
      run_scheduler ()

(* =================================================================
   §14  Test runner
   ================================================================= *)

(** Result of running a single test. *)
type test_result =
  | TestPass
  | TestFail of string  (** failure message *)
  | TestError of string (** unexpected exception *)

(** [msg] with every non-empty line indented by [indent] (a failure report
    has blank lines, which stay blank). *)
let indent_lines (indent : string) (msg : string) : string =
  String.concat "\n"
    (List.map (fun l -> if l = "" then "" else indent ^ l)
       (String.split_on_char '\n' msg))

(** Collect all [DTest], [DSetup], and [DSetupAll] nodes from the module,
    flattening [DDescribe] groups (prefixing test names with describe label). *)
let collect_test_decls (m : module_) :
    expr option * expr option * (string * expr * span) list =
  let setup_ref     = ref None in
  let setup_all_ref = ref None in
  let tests         = ref [] in
  let rec collect_decl prefix d =
    match d with
    | DTest (tdef, sp) ->
      let full_name = if prefix = "" then tdef.test_name
                      else prefix ^ " " ^ tdef.test_name in
      tests := (full_name, tdef.test_body, sp) :: !tests
    | DDescribe (name, decls, _) ->
      let new_prefix = if prefix = "" then name else prefix ^ " " ^ name in
      List.iter (collect_decl new_prefix) decls
    | DSetup (body, _)    -> setup_ref     := Some body
    | DSetupAll (body, _) -> setup_all_ref := Some body
    | _ -> ()
  in
  List.iter (collect_decl "") m.mod_decls;
  (!setup_all_ref, !setup_ref, List.rev !tests)

(** Run the test suite in [m] with the given options.
    Returns [(total, n_failed, failures)] so the caller can emit a summary.
    [~verbose] — emit each test name instead of dots.
    [~quiet]   — suppress all output; just return counts and failure list.
    [~filter]  — only run tests whose name contains this substring.

    Output:
      - Dot mode (default):  prints one `.` per pass, `F` per fail, then "Finished" line.
      - Verbose mode:        prints `✓ name` / `✗ name  (msg)`, then "Finished" line.
      - Quiet mode:          no output at all; caller handles reporting.

    Exit-code contract: the caller is responsible for exiting 1 if failures > 0.
    [~capture_io] — when true, suppress print/log output during each test and
    include it in the failure message if the test fails.  Opt-in via @capture_io
    in the test source. *)
let run_tests ?(verbose=false) ?(quiet=false) ?(dot_stream=false) ?(filter="") ?(capture_io=false) (m : module_) : int * int * (string * string) list =
  (* Build the module environment (registers all fns, lets, etc.).  The
     launch request of a test file is its module's `needs` line. *)
  let env = eval_module_env ~launch:(March_ast.Cap_request.test_request m) m in
  let (setup_all_opt, setup_opt, tests) = collect_test_decls m in
  (* Apply filter *)
  let tests = if filter = "" then tests
              else List.filter (fun (name, _, _) ->
                     let lname = String.lowercase_ascii name in
                     let lpat  = String.lowercase_ascii filter in
                     let n = String.length lname and p = String.length lpat in
                     let rec check i =
                       if i + p > n then false
                       else if String.sub lname i p = lpat then true
                       else check (i + 1)
                     in check 0
                   ) tests in
  (* Run setup_all once *)
  (match setup_all_opt with
   | Some body -> (try let _ = eval_expr env body in ()
                   with exn ->
                     Printf.eprintf "setup_all failed: %s\n%!" (Printexc.to_string exn))
   | None -> ());
  let total = List.length tests in
  let failures = ref [] in
  if not verbose && not quiet then Printf.printf "%!" else ();
  List.iter (fun (name, body, test_span) ->
    (* Run per-test setup *)
    (match setup_opt with
     | Some s -> (try let _ = eval_expr env s in ()
                  with exn ->
                    Printf.eprintf "setup failed for \"%s\": %s\n%!" name (Printexc.to_string exn))
     | None -> ());
    (* Clear the March call stack so a previous failing test's frames
       don't bleed into the next test's error message. *)
    clear_march_stack ();
    (* When capture_io is enabled, redirect print/log into a per-test buffer. *)
    let cap_buf = if capture_io then Some (Buffer.create 128) else None in
    (match cap_buf with Some b -> test_capture_buf := Some b | None -> ());
    (* A failure is a rendered report (lib/errors/test_report.ml): an
       assertion's or a property's as it is, any other panic inside the
       test's own header (the `test "..."` line under a caret), as the
       compiled runner (march_test_run) prints it. *)
    let module R = March_errors.Test_report in
    let panicked msg =
      (* `panic(msg)` reaches here as "panic: msg"; the compiled runner gets
         the bare message, and the header already says it panicked. *)
      let msg =
        if String.starts_with ~prefix:"panic: " msg
        then String.sub msg 7 (String.length msg - 7) else msg in
      if R.is_report msg then TestFail msg
      else TestFail (R.fill_panic (R.panic_header ~span:test_span) msg) in
    let result =
      try
        let _ = eval_expr env body in
        TestPass
      with
      | Assert_failure msg -> TestFail msg
      | Eval_error msg     -> panicked msg
      | Match_failure msg  -> panicked ("match failure: " ^ msg)
      | exn                -> TestError (Printexc.to_string exn)
    in
    test_capture_buf := None;
    let captured = match cap_buf with
      | Some b -> Buffer.contents b
      | None -> ""
    in
    (* Append captured output to failure message when non-empty. *)
    let with_output msg =
      if captured = "" then msg
      else msg ^ "\n\n--- captured output ---\n" ^ String.trim captured
    in
    if quiet then begin
      (* Collect failures silently *)
      (match result with
       | TestPass -> ()
       | TestFail msg -> failures := (name, with_output msg) :: !failures
       | TestError msg -> failures := (name, with_output ("error: " ^ msg)) :: !failures)
    end else if verbose then begin
      match result with
      | TestPass ->
        Printf.printf "  ✓ %s\n%!" name
      | TestFail msg ->
        let full = with_output msg in
        Printf.printf "  ✗ %s\n%s\n%!" name (indent_lines "    " full);
        failures := (name, full) :: !failures
      | TestError msg ->
        let full = with_output ("error: " ^ msg) in
        Printf.printf "  ✗ %s\n    %s\n%!" name
          (String.concat "\n    " (String.split_on_char '\n' full));
        failures := (name, full) :: !failures
    end else begin
      (match result with
       | TestPass ->
         if dot_stream then Printf.printf "\027[32m.\027[0m%!"
         else Printf.printf ".%!"
       | TestFail msg ->
         if dot_stream then Printf.printf "\027[31mF\027[0m%!"
         else Printf.printf "F%!";
         failures := (name, with_output msg) :: !failures
       | TestError msg ->
         if dot_stream then Printf.printf "\027[31mE\027[0m%!"
         else Printf.printf "E%!";
         failures := (name, with_output ("error: " ^ msg)) :: !failures)
    end
  ) tests;
  let n_failed = List.length !failures in
  if not quiet && not dot_stream then begin
    if not verbose then Printf.printf "\n%!";
    (* Print failure details in dot mode *)
    if not verbose && !failures <> [] then begin
      Printf.printf "\n%d failure(s):\n\n" (List.length !failures);
      List.iter (fun (name, msg) ->
        Printf.printf "FAIL: \"%s\"\n%s\n\n" name (indent_lines "  " msg)
      ) (List.rev !failures)
    end;
    Printf.printf "Finished: %d test%s, %d failure%s\n%!"
      total (if total = 1 then "" else "s")
      n_failed (if n_failed = 1 then "" else "s")
  end;
  (total, n_failed, List.rev !failures)

(* =================================================================
   §15  Doctest runner
   ================================================================= *)

(** Run all doctests extracted from [fn_doc] fields in the module.

    [parse_expr] converts a source string to an AST [expr].  It is injected
    by the caller so that [march_eval] does not need to depend on [march_parser].

    Returns [(total, n_failed, failures)] with the same contract as [run_tests].
    Output format mirrors [run_tests]:
      Verbose   — "  ✓ doctest Option.is_some (1)"
      Dot mode  — one '.' per pass, 'F' per fail, 'E' per error
      Quiet     — no output; caller handles reporting. *)
let run_doctests ?(verbose=false) ?(quiet=false) ?(filter="")
    ?(keep_file : string -> bool = fun _ -> true)
    ~(parse_expr : string -> expr)
    (m : module_) : int * int * (string * string) list =
  (* Doctests belong to every documented function in the merged module whose
     source file [keep_file] accepts, not only to the test file.  The driver passes a [keep_file] that drops the
     stdlib's functions for a project's test file: a project's test run is
     about the project, and a stdlib doctest evaluated beside a test file's
     own `fn identity(a, b, c)` fails for no fault of either.  One launch, as the REPL's: the full authority, narrowed by
     MARCH_GRANT / --grant (ocap phase 4); a fresh launch also drops the
     test file's own authority, which [run_tests] set in this process.  Each
     function's doctests then run under the authority its own module
     declares (below), not under that launch. *)
  let eval_env decls = eval_module_env ~launch:("IO", false) { m with mod_decls = decls } in
  let entry_file = m.mod_name.span.file in
  let is_entry_file f = f = entry_file in
  (* A doctest documents its own module, so its names mean what they mean
     there.  Three envs:
     - [`Entry]: the test file's own top-level functions see the whole module.
     - [`Entry_nested]: a module nested in the test file does not see the
       file's top-level `import`/`alias` lines.  An `import Json` adds bare
       `to_string`, `parse`, ... ahead of the prelude's; a Simd doctest
       calling `to_string` then reached `Json.to_string` and overflowed the
       stack.
     - [`Library]: a function from another file (the prelude, a stdlib or
       project module) sees none of the test file's declarations: a test
       helper `pfn show` replaced the prelude's `show` in the stdlib's
       doctests. *)
  let is_top_use = function DUse _ | DAlias _ -> true | _ -> false in
  let library_decls =
    List.filter (fun d ->
        match top_level_decl_file d, d with
        | Some f, _ -> not (is_entry_file f)
        | None, DMod (name, _, _, _) -> not (is_entry_file name.span.file)
        | None, _ -> true) m.mod_decls in
  let eval_scope = function
    | `Entry -> eval_env m.mod_decls
    | `Entry_nested -> eval_env (List.filter (fun d -> not (is_top_use d)) m.mod_decls)
    | `Library -> eval_env library_decls in
  (* The layers a doctest of a function runs inside: its module's `needs`
     line, a [ByModNeeds] layer (a module with no `needs` line requests
     nothing), then the function's own `needs` clause, the frame a call of
     it enters, so that call pushes nothing more.  Doctest bodies are not
     typechecked, so the module layer carries unscoped entries too: the
     static check that enforces those on the module's code never sees a
     doctest.  [None] with no [Authority] loaded (no stdlib), which has
     nothing to enforce with. *)
  let mod_layers : (string, value) Hashtbl.t = Hashtbl.create 16 in
  let layers_of mod_name mod_needs qname (def : fn_def) : env -> value list =
    fun env ->
      match List.assoc_opt "Authority.frame_layer" env with
      | None -> []
      | Some fl ->
        let mod_layer =
          match Hashtbl.find_opt mod_layers mod_name with
          | Some l -> l
          | None ->
            let text, _ = March_ast.Cap_request.request_of_entries mod_needs in
            let l =
              match apply fl [ VString mod_name; VString text ] with
              | VCon (tag, [ _; t; scopes ]) ->
                VCon (tag, [ VCon ("ByModNeeds", [ VString mod_name ]); t; scopes ])
              | _ -> failwith "internal error: Authority.frame_layer built no Layer"
            in
            Hashtbl.replace mod_layers mod_name l;
            l
        in
        match def.fn_needs with
        | Some (entries, _) when def.fn_name.txt <> "main" ->
          let text, _ = March_ast.Cap_request.request_of_entries entries in
          [ mod_layer; apply fl [ VString qname; VString text ] ]
        | _ -> [ mod_layer ]
  in
  (* Collect (qualified_fn_name, doc_string, layers) triples, walking nested
     mods; each mod's own `needs` line (a nested mod inherits none). *)
  let rec collect_docs prefix mod_name decls =
    let mod_needs = March_ast.Cap_request.needs_of decls in
    List.concat_map (fun decl ->
      match decl with
      | DFn (def, _) ->
        (match def.fn_doc with
         | None -> []
         | Some _ when not (keep_file def.fn_name.span.file) -> []
         | Some doc ->
           let qname = if prefix = "" then def.fn_name.txt
                       else prefix ^ "." ^ def.fn_name.txt in
           let scope =
             if not (is_entry_file def.fn_name.span.file) then `Library
             else if prefix = "" then `Entry else `Entry_nested in
           [(qname, doc, layers_of mod_name mod_needs qname def, scope)])
      | DMod (mname, _, inner, _) ->
        let new_prefix = if prefix = "" then mname.txt
                         else prefix ^ "." ^ mname.txt in
        collect_docs new_prefix new_prefix inner
      | _ -> [])
    decls
  in
  let fn_docs = collect_docs "" m.mod_name.txt m.mod_decls in
  (* Expand docs into (test_name, example, layers) list *)
  let tests =
    List.concat_map (fun (fname, doc, layers, scope) ->
      let examples = March_doctest.Doctest.extract doc in
      List.mapi (fun i ex ->
        let name = Printf.sprintf "doctest %s (%d)" fname (i + 1) in
        (name, ex, (layers, scope))
      ) examples
    ) fn_docs
  in
  (* Run [k] inside [layers] (entered with Authority.enter_fn, as a frame
     is), the slot restored on leaving even when [k] raises. *)
  let under env layers k =
    match layers env with
    | [] -> k ()
    | ls ->
      let enter = lookup "Authority.enter_fn" env in
      let saved = !Eval_builtins.cap_slot in
      Fun.protect ~finally:(fun () -> Eval_builtins.cap_slot := saved)
        (fun () -> List.iter (fun l -> ignore (apply enter [ l ])) ls; k ())
  in
  (* Filter *)
  let tests =
    if filter = "" then tests
    else List.filter (fun (name, _, _) ->
           let lname = String.lowercase_ascii name in
           let lpat  = String.lowercase_ascii filter in
           let n = String.length lname and p = String.length lpat in
           let rec check i =
             if i + p > n then false
             else if String.sub lname i p = lpat then true
             else check (i + 1)
           in check 0
         ) tests
  in
  let total    = List.length tests in
  let failures = ref [] in
  (* [eval_module_env] resets the interpreter's global tables (impls,
     constructors, actors), so each scope is evaluated right before its own
     doctests, and they run grouped by scope. *)
  List.iter (fun scope ->
  match List.filter (fun (_, _, (_, s)) -> s = scope) tests with
  | [] -> ()
  | tests ->
  let env = eval_scope scope in
  List.iter (fun (name, ex, (layers, _)) ->
    clear_march_stack ();
    let result =
      (try
         let expr   = parse_expr ex.March_doctest.Doctest.ex_source in
         let v      = under env layers (fun () -> eval_expr env expr) in
         let actual = value_to_string v in
         (match ex.March_doctest.Doctest.ex_expected with
          | March_doctest.Doctest.ExpectOutput expected ->
            if actual = expected then TestPass
            else TestFail (Printf.sprintf "expected: %s\n  got:      %s" expected actual)
          | March_doctest.Doctest.ExpectPanic expected ->
            TestFail (Printf.sprintf "expected panic %S\n  but got: %s" expected actual)
          | March_doctest.Doctest.ExpectNothing ->
            TestPass)
       with
       | Eval_error msg ->
         (match ex.March_doctest.Doctest.ex_expected with
          | March_doctest.Doctest.ExpectPanic expected ->
            (* Panic messages are raised as "panic: <msg>"; strip the prefix *)
            let panic_tag = "panic: " in
            let actual_msg =
              if String.length msg > String.length panic_tag &&
                 String.sub msg 0 (String.length panic_tag) = panic_tag
              then String.sub msg (String.length panic_tag)
                     (String.length msg - String.length panic_tag)
              else msg
            in
            if actual_msg = expected then TestPass
            else TestFail (Printf.sprintf "expected panic %S\n  got panic: %s" expected actual_msg)
          | _ ->
            TestError msg)
       | exn ->
         TestError (Printexc.to_string exn))
    in
    if quiet then begin
      match result with
      | TestPass -> ()
      | TestFail msg -> failures := (name, msg) :: !failures
      | TestError msg -> failures := (name, "error: " ^ msg) :: !failures
    end else if verbose then begin
      match result with
      | TestPass ->
        Printf.printf "  ✓ %s\n%!" name
      | TestFail msg ->
        Printf.printf "  ✗ %s\n    %s\n%!" name
          (String.concat "\n    " (String.split_on_char '\n' msg));
        failures := (name, msg) :: !failures
      | TestError msg ->
        Printf.printf "  ✗ %s (error: %s)\n%!" name msg;
        failures := (name, "error: " ^ msg) :: !failures
    end else begin
      match result with
      | TestPass  -> Printf.printf "\027[32m.\027[0m%!"
      | TestFail msg ->
        Printf.printf "\027[31mF\027[0m%!";
        failures := (name, msg) :: !failures
      | TestError msg ->
        Printf.printf "\027[31mE\027[0m%!";
        failures := (name, "error: " ^ msg) :: !failures
    end
  ) tests) [ `Library; `Entry_nested; `Entry ];
  let n_failed = List.length !failures in
  if not quiet then begin
    if not verbose then Printf.printf "\n%!";
    if not verbose && !failures <> [] then begin
      Printf.printf "\n%d failure(s):\n\n" (List.length !failures);
      List.iter (fun (name, msg) ->
        Printf.printf "FAIL: \"%s\"\n%s\n\n" name (indent_lines "  " msg)
      ) (List.rev !failures)
    end;
    Printf.printf "Finished: %d doctest%s, %d failure%s\n%!"
      total (if total = 1 then "" else "s")
      n_failed (if n_failed = 1 then "" else "s")
  end;
  (total, n_failed, List.rev !failures)
