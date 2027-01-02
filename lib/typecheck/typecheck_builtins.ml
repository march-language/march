(** The built-in world: the type constants, the capability tables, and the
    base environment every March module starts from.

    [t_int] … [t_vault], [span_is_stdlib], [builtin_cap_table], the
    capability-path primitives ([cap_subsumes], [cap_path_of_names],
    [cap_paths_in_surface_ty]), the standard interfaces and impls (§9b — Eq,
    Ord, Show, Hash), [builtin_bindings] (the second-largest definition in the
    checker), [builtin_types], [builtin_ctors] and [base_env].  Lifted
    verbatim out of [Typecheck] (§9/§9b) on 2026-08-26.

    This is the [eval.ml] [base_env] analogue: long, mostly literal, low-risk,
    high volume.  Its only dependencies were four names in the type/env core
    ([fresh_var], [make_env], [add_ctor], [bind_vars]), which is why it could
    not move until Task 6.3 had.

    [open], not [include], for the two core modules: [Typecheck] includes all
    three, and including the same definitions twice is a multiple-definition
    error.

    See specs/plans/2026-08-19-compiler-file-decomposition.md (Phase 6,
    Task 6.4). *)

open Typecheck_journal
open Typecheck_types
open Typecheck_env


(* =================================================================
   §9  Built-in types + base environment
   ================================================================= *)

let t_int    = TCon ("Int",    [])
let t_float  = TCon ("Float",  [])
let t_bool   = TCon ("Bool",   [])
let t_string = TCon ("String", [])
let t_unit   = TTuple []
let t_atom   = TCon ("Atom",   [])

let t_list   a     = TCon ("List",   [a])
let t_option a     = TCon ("Option", [a])
let t_result a e   = TCon ("Result", [a; e])
let t_pid    a     = TCon ("Pid",    [a])
let t_vault  v     = TCon ("Vault",  [v])

let _t_list   = t_list
let _t_option = t_option
let _t_result = t_result
let _t_pid    = t_pid

(* =================================================================
   Capability hierarchy for needs / Cap checking.
   Moved to March_caps.Cap_lattice (Phase5C-A.1) — shared with
   March_refinecheck.Cap_infer, which previously carried a verbatim
   duplicate of this table.
   ================================================================= *)

(** Source files loaded as the standard library, set by the driver.

    [prelude.march] is deliberately unwrapped into GLOBAL scope, so its
    declarations are prepended to the ENTRY module's decl list and are
    indistinguishable from the user's own by shape alone. Check 1b dedups its
    body-scan to one (capability, span) pair and keeps the FIRST, so a
    capability prelude also uses got a prelude span — which the driver's
    [is_user_file] filter then discarded, silently.

    Measured: [println] in a plain function body produced NO Check 1b warning
    while [file_exists] in the same module did, purely because prelude calls
    [println] three times and never calls [file_exists]. The diagnostic was
    generated and thrown away. That suppressed Check 1b for every capability
    the standard library happens to use, not just IO.Console.

    Mirrors [Refine_check.stdlib_source_files], which exists for the same
    "whose declaration is this really?" question. *)
let stdlib_source_files : string list ref = ref []

(* When set, [check_module_core] runs the `--check`-side capability ceiling
   ([check_stdlib_mediated_ceiling]): every user module's stdlib-mediated
   capability use must be covered by its own [needs]. Off by default so the
   interpreter/eval/LSP/test paths are unaffected unless they opt in; the
   driver sets it on the `--check`/`--check-json` path (respecting
   `--no-cap-strict`), giving those paths parity with `--compile`'s TIR-side
   ceiling for the common stdlib-mediated route. Deliberately a strict SUBSET
   of the `--compile` ceiling — it under-reports rather than risk breaking a
   build `--compile` accepts. *)
let cap_strict_ceiling : bool ref = ref false

(** Whether source file [f] is one of the standard library's. The ONE
    predicate for "this code is the stdlib's": [span_is_stdlib] below, the
    stdlib-only builtin gate (the resolution-time check in [Typecheck.infer_expr]'s [EVar] arm) and the
    driver's diagnostic filter (bin/main.ml, [user_diag_file]) all go through
    it, so the gate can never admit code the filter shows as the user's, or
    reject code whose error the filter then hides. *)
(* The directories the standard library was loaded FROM: the resolved stdlib
   root each loader (the driver's [Toolchain.load_stdlib], the LSP's
   [Analysis.load_stdlib]) read its modules out of, as a real path. A file
   whose real path lies under one of them is the stdlib's even when it was
   named on the command line under another spelling (`march --check
   $MARCH_STDLIB/actor.march`). This is provenance, not a name: the driver
   used to add any entry file whose BASENAME matched the stdlib manifest to
   [stdlib_source_files], so a user's own `json.march` was exempt from the
   stdlib-only builtin gate (2026-09-24-dd-review-stdlib-only-gate-entry-
   named-like-stdlib.md). *)
let stdlib_roots : string list ref = ref []

(* Canonicalisation is supplied by the loader ([Unix.realpath] in the driver
   and the LSP) rather than called here: this library is also linked into
   the browser REPL, which has no filesystem and registers no root. *)
let stdlib_realpath : (string -> string option) ref = ref (fun _ -> None)

let realpath_opt (f : string) : string option = !stdlib_realpath f

let note_stdlib_root (dir : string) : unit =
  match realpath_opt dir with
  | Some r when not (List.mem r !stdlib_roots) -> stdlib_roots := r :: !stdlib_roots
  | _ -> ()

(* [realpath] per distinct span file, memoised: [span_is_stdlib] is asked on
   every gated reference and on every diagnostic the driver filters. The
   memo is keyed on the roots too, so a root registered after a miss is
   not shadowed by a stale negative answer. *)
let under_root_memo : (string list * string, bool) Hashtbl.t = Hashtbl.create 64

let file_under_stdlib_root (f : string) : bool =
  match !stdlib_roots with
  | [] -> false
  | roots ->
    let key = (roots, f) in
    (match Hashtbl.find_opt under_root_memo key with
     | Some b -> b
     | None ->
       let b =
         f <> "" && f <> Ast.dummy_span.Ast.file
         && (match realpath_opt f with
             | None -> false
             | Some r ->
               List.exists (fun root ->
                   let n = String.length root in
                   String.length r > n
                   && String.sub r 0 n = root
                   && r.[n] = '/')
                 roots)
       in
       Hashtbl.replace under_root_memo key b;
       b)

(* [List.mem f !stdlib_source_files] as a set lookup.  The list holds every
   stdlib file (about 150) and the refinement checker asks per resolved name;
   on a large program the linear scan was a tenth of the refinement stage.
   The set is rebuilt whenever the ref holds another list. *)
let stdlib_source_set : (string list * (string, unit) Hashtbl.t) ref = ref ([], Hashtbl.create 1)

let in_stdlib_source_files (f : string) : bool =
  let files = !stdlib_source_files in
  let cached, set = !stdlib_source_set in
  let set =
    if cached == files then set
    else begin
      let set = Hashtbl.create (2 * List.length files + 1) in
      List.iter (fun x -> Hashtbl.replace set x ()) files;
      stdlib_source_set := (files, set);
      set
    end
  in
  Hashtbl.mem set f

let file_is_stdlib (f : string) : bool =
  in_stdlib_source_files f || file_under_stdlib_root f

(* A stdlib file named by its path under the stdlib root, `stdlib/<rel>`, so
   what a test-failure header prints (and a compiled `assert` embeds) does
   not depend on where the compiler is installed or which spelling found the
   file.  Any other file keeps its own name. *)
let stdlib_display_path (f : string) : string =
  let under_root =
    match !stdlib_roots with
    | [] -> None
    | roots ->
      (match realpath_opt f with
       | None -> None
       | Some r ->
         List.find_map (fun root ->
             let n = String.length root in
             if String.length r > n && String.sub r 0 n = root && r.[n] = '/' then
               Some (String.sub r (n + 1) (String.length r - n - 1))
             else None)
           roots)
  in
  match under_root with
  | Some rel -> "stdlib/" ^ rel
  | None -> f

let () = March_errors.Test_report.display_file := stdlib_display_path

let span_is_stdlib (sp : Ast.span) : bool =
  file_is_stdlib sp.Ast.file

(** Whether [f] is one of the stdlib's own test files: under [test/stdlib/]
    next to a registered stdlib root (the source tree's [stdlib/], or the
    staged copy under [_build]). These test internal functions directly
    ([NodeQueue.start], [PeerRegistry.make], ...), so they may name
    [@[stdlib_internal]] functions; nothing else is relaxed. An installed
    compiler's stdlib has no such sibling, and a user who can write next to
    the stdlib can already edit the stdlib itself. *)
let stdlib_test_memo : (string list * string, bool) Hashtbl.t = Hashtbl.create 16

let file_is_stdlib_test (f : string) : bool =
  match !stdlib_roots with
  | [] -> false
  | roots ->
    let key = (roots, f) in
    (match Hashtbl.find_opt stdlib_test_memo key with
     | Some b -> b
     | None ->
       let b =
         f <> "" && f <> Ast.dummy_span.Ast.file
         && (match realpath_opt f with
             | None -> false
             | Some r ->
               let under d =
                 match realpath_opt d with
                 | None -> false
                 | Some d ->
                   let n = String.length d in
                   String.length r > n && String.sub r 0 n = d && r.[n] = '/' in
               List.exists (fun root ->
                   let parent = Filename.dirname root in
                   under (Filename.concat parent "test/stdlib")
                   (* A dune build's staged stdlib, <repo>/_build/default/stdlib:
                      the test files are read from the source tree. *)
                   || (Filename.basename parent = "default"
                       && Filename.basename (Filename.dirname parent) = "_build"
                       && under (Filename.concat
                                   (Filename.dirname (Filename.dirname parent))
                                   "test/stdlib")))
                 roots)
       in
       Hashtbl.replace stdlib_test_memo key b;
       b)

(** The file tag of the control plane's generated wiring, the one generated
    file that drives the stdlib's raw-fd cluster plumbing ([ClusterNode.handshake],
    [NetKernel.send_frame], ...). It must equal [Hot_reload.control_wiring_file]
    (lib/tir cannot be named from here; test_stdlib_only pins the two equal). *)
let control_wiring_file = "<control>"

(** The file name of the test build's generated dispatch wrappers
    ([Io_ops_gen.dispatch_wrappers_source], injected by the driver): they read
    the mock registry, so they may name the stdlib-only builtins. *)
let cap_dispatch_file = "<cap-dispatch>"

(** Whether a reference at [sp] may name a [@[stdlib_internal]] function: the
    stdlib's own code, or the compiler's generated control wiring. The driver
    refuses an input file named like a generated-code tag (bin/main.ml,
    [add_input]), so a user file cannot carry `<control>`. The stdlib-only
    builtin gate uses it too: the wiring reads the clock and spawns tasks
    with the raw builtins, which ocap phase 4 gated. *)
let span_may_name_internal (sp : Ast.span) : bool =
  span_is_stdlib sp || String.equal sp.Ast.file control_wiring_file
  || String.equal sp.Ast.file cap_dispatch_file
  || file_is_stdlib_test sp.Ast.file

(** Builtins only the standard library may reference, each with the
    suggestion the error gives user code instead (e.g.
    [("pid_of_int", "use `Actor.pid_from_int(n)` (a checked operation under `Actor.Introspect`)")]).

    A call or value reference to one of these names from code outside the
    stdlib ([span_is_stdlib]) is a type error; the check is
    the resolution-time gate in [Typecheck.infer_expr]'s [EVar] arm. It exists for builtins that
    forge authority, which user code must reach through a capability-taking
    stdlib wrapper (specs/plans/2026-09-21-distributed-authority-and-deploys-plan.md,
    II.1 and II.4.4). Search and docs are unaffected: the gate is at the
    reference, not the listing.

    Populated by build step 2 of that plan (unforgeable local references,
    specs/progress/2026-09-22-dd-step02-unforgeable-references.md): the four
    reference-forging builtins, reachable from user code only through the
    `Actor` wrappers, checked under the capability kind `Actor.Introspect`
    or taking a `Cap(Actor.Introspect)` minted by `Actor.introspect()`. A ref
    so tests can install an entry around a
    single check. *)
let stdlib_only : (string * string) list ref = Typecheck_env.stdlib_only

(** The source files a list of loaded stdlib declarations came from: every
    file named by a [DFn] span or a [DMod] span, recursively. A file is what
    the driver's [load_stdlib_file] stamps on every span of one stdlib
    module, so this is the identity [stdlib_source_files] wants: a set
    derived from what was actually loaded, whether from disk or from the
    AST cache (whose spans carry whatever directory the entry was written
    from), rather than from a hand-maintained list. Declarations arriving
    via `MARCH_LIB_PATH` are user decls, not stdlib decls, so a vendored or
    forked `List` is correctly not in this set.

    Both no-file spellings are excluded. `""` is what a string-parsed
    fixture carries; `"<none>"` is [Ast.dummy_span]'s, and the loaders give
    every stdlib module's wrapping [DMod] a dummy span; so without this the
    sentinel would be a member of the identity set on every production run,
    and any `fn length` inside a `mod List` that happened to carry a dummy
    span would be certified as the standard library's. No such declaration
    is reachable today (desugar's synthesized [DFn]s all reuse their source
    declaration's real span), but admitting the sentinel is precisely the
    class of wrong fact this gate exists to prevent, so the route is closed
    rather than argued about. *)
let stdlib_span_files (decls : Ast.decl list) : string list =
  let seen = Hashtbl.create 64 in
  let add (sp : Ast.span) =
    let f = sp.Ast.file in
    if f <> "" && f <> Ast.dummy_span.Ast.file then Hashtbl.replace seen f ()
  in
  let rec go ds =
    List.iter
      (function
        | Ast.DMod (_, _, inner, sp) -> add sp; go inner
        | Ast.DFn (_, sp) -> add sp
        | _ -> ())
      ds
  in
  go decls;
  Hashtbl.fold (fun f () acc -> f :: acc) seen []

(** Record [decls] as the standard library's: their files join
    [stdlib_source_files]. Every loader of the stdlib (the driver's
    [Toolchain.load_stdlib], the LSP's [Analysis.load_stdlib]) calls this on
    what it loaded, so every entry point that then typechecks those
    declarations (driver, `march test`, `march check`, the REPL and its JIT,
    the LSP's cached base env) exempts the stdlib's own calls to a
    [stdlib_only] builtin without each having to remember to. A union, so a
    second loader (or a driver that also sets the ref itself) never narrows
    what an earlier one recorded. *)
let note_stdlib_decls (decls : Ast.decl list) : unit =
  List.iter
    (fun f -> if not (List.mem f !stdlib_source_files) then
        stdlib_source_files := f :: !stdlib_source_files)
    (stdlib_span_files decls)

(** Maps builtin function names to the IO capability they require.
    Used by the body-scanning pass (Phase 2) to detect missing [needs] declarations. *)
let builtin_cap_table : (string * string) list = [
  ("gpu_dispatch_check_raw", "IO.Gpu.Dispatch");
  ("gpu_readback_check_raw", "IO.Gpu.Readback");
  (* ocap phase 2 (Task 10): only OPENS are charged. An operation on a handle
     the caller already holds (a File.Handle, File.Dir, Socket, Listener,
     Udp.UdpSocket, Tls.TlsConn/TlsCtx, WebSocket.WsSocket or Process) needs no
     capability: the open was checked, and since this phase a handle is
     unforgeable (its raw builtins are stdlib-only, [Typecheck_env.stdlib_only]).
     The removed use builtins are listed in
     specs/todos/2026-11-10-ocap-p1-handle-uses-not-capability-ops.md. *)
  (* IO.Console *)
  ("println",               "IO.Console");
  ("print",                 "IO.Console");
  ("print_line",            "IO.Console");
  ("print_stderr",          "IO.Console");
  (* stdin reads: uncharged until ocap phase 1 (2026-11-10) *)
  ("io_read_line",          "IO.Console");
  ("io_read_line_opt",      "IO.Console");
  ("io_read_byte",          "IO.Console");
  (* IO.FileRead *)
  ("file_exists",           "IO.FileRead");
  ("file_read",             "IO.FileRead");
  ("file_open",             "IO.FileRead");
  ("file_stat",             "IO.FileRead");
  ("dir_exists",            "IO.FileRead");
  ("dir_list",              "IO.FileRead");
  (* dir_open opens a File.Dir (File.open_dir). The handle-taking
     file_open_at / dir_list_at are charged nothing: the directory came from
     a checked open (ocap phase 2). *)
  ("dir_open",              "IO.FileRead");
  ("csv_open",              "IO.FileRead");
  (* IO.FileWrite *)
  ("file_write",            "IO.FileWrite");
  ("file_append",           "IO.FileWrite");
  ("file_append_sync",      "IO.FileWrite");
  (* file_open_write opens a stream for writing (File.open_write). The
     handle-taking file_write_handle / file_seek are charged nothing: the
     handle came from a checked open (ocap phase 2). *)
  ("file_open_write",       "IO.FileWrite");
  (* dir_open_write is dir_open for a write-capable File.Dir
     (File.open_dir_write): the same open, charged IO.FileWrite. *)
  ("dir_open_write",        "IO.FileWrite");
  ("file_delete",           "IO.FileWrite");
  ("file_symlink",          "IO.FileWrite");
  ("file_read_link",        "IO.FileRead");
  ("file_real_path",        "IO.FileRead");
  ("file_rename",           "IO.FileWrite");
  ("dir_mkdir",             "IO.FileWrite");
  ("dir_mkdir_p",           "IO.FileWrite");
  ("dir_rmdir",             "IO.FileWrite");
  ("dir_rm_rf",             "IO.FileWrite");
  (* IO.FileSystem — needs both read+write *)
  ("file_copy",             "IO.FileSystem");
  (* IO.NetConnect *)
  ("tcp_connect",           "IO.NetConnect");
  ("tcp_connect_timeout",   "IO.NetConnect");
  ("unix_connect",          "IO.NetConnect");
  ("dist_monitor_register", "IO.NetConnect");
  ("dist_monitor_pending",  "IO.NetConnect");
  ("dist_monitor_ack",      "IO.NetConnect");
  ("dist_monitor_forget_node", "IO.NetConnect");
  (* IO.WebSocket — a least-privilege sub-cap of IO.NetConnect. Its
     builtins (ws_recv / ws_send / ws_send_queued / ws_abort / ws_select) act on a WebSocket.WsSocket the
     HTTP server's upgrade hands over, so since ocap phase 2 they charge
     nothing; the capability stays declarable. *)
  (* IO.Network *)
  ("dns_resolve",           "IO.Network");
  (* IO.NetListen *)
  ("tcp_listen",            "IO.NetListen");
  ("udp_open",              "IO.NetConnect");
  ("udp_resolve",           "IO.NetConnect");
  ("quic_listen",           "IO.NetListen");
  ("http_server_listen",    "IO.NetListen");
  ("http_server_spawn_n",   "IO.NetListen");
  ("http_server_wait",      "IO.NetListen");
  ("http_server_bind_host", "IO.NetListen");
  ("http_server_plain_listener", "IO.NetListen");
  ("http_server_add_listener", "IO.NetListen");
  ("http_server_set_timeouts",   "IO.NetListen");
  ("http_server_set_max_request", "IO.NetListen");
  ("http_server_set_main_protocols", "IO.NetListen");
  ("http_server_set_http3", "IO.NetListen");
  ("http_server_tls_configure",  "IO.NetListen");
  ("http_server_reload_tls",     "IO.NetListen");
  (* IO.Process *)
  ("process_env",           "IO.Process");
  ("process_set_env",       "IO.Process");
  ("process_cwd",           "IO.Process");
  ("process_argv",          "IO.Process");
  ("process_pid",           "IO.Process");
  ("process_exit",          "IO.Process");
  ("process_spawn_sync",    "IO.Process");
  ("process_spawn_inherit", "IO.Process");
  ("process_spawn_lines",   "IO.Process");
  ("process_spawn_async",   "IO.Process");
  (* IO.Clock *)
  ("unix_time",             "IO.Clock");
  ("unix_time_ms",          "IO.Clock");
  ("uuid_v7",               "IO.Clock");
  (* IO.Random *)
  ("random_bytes",          "IO.Random");
  ("stdlib_random_bytes",   "IO.Random");
  ("random_int",            "IO.Random");
  ("uuid_v4",               "IO.Random");
  (* IO.Signal *)
  ("signal_watch",          "IO.Signal");
  ("signal_unwatch",        "IO.Signal");
  ("signal_raise_self",     "IO.Signal");
  (* IO.Spawn *)
  ("task_spawn",            "IO.Spawn");
  ("task_spawn_link",       "IO.Spawn");
  ("task_spawn_steal",      "IO.Spawn");
  ("task_spawn_with_cancel","IO.Spawn");
  ("get_work_pool",         "IO.Spawn");
  (* Vault is IN MEMORY: nothing a read does escapes the process, so a lookup
     carries no ambient authority and needs no capability. What IS authority is
     (a) turning a NAME into a table handle — vault_acquire_typed and the raw
     vault_new/vault_whereis, the
     File.open(path) shape — and (b) mutating state other actors observe.
     Those keep IO.Mut. See lib/caps/cap_symbols.ml for the full note. *)
  (* IO.Mut — shared mutable state via Vault *)
  ("vault_acquire_typed",   "IO.Mut");
  ("vault_new",             "IO.Mut");
  ("vault_set",             "IO.Mut");
  ("vault_set_ttl",         "IO.Mut");
  ("vault_drop",            "IO.Mut");
  ("vault_update",          "IO.Mut");
  ("vault_put_new",         "IO.Mut");
  ("vault_incr",            "IO.Mut");
  ("vault_push_capped",     "IO.Mut");
  ("vault_ns_set",          "IO.Mut");
  ("vault_ns_get",          "IO.Mut");
  ("vault_ns_drop",         "IO.Mut");
  ("vault_whereis",         "IO.Mut");
  ("vault_reap",            "IO.Mut");
  ("vault_close",           "IO.Mut");
  (* IO.NetConnect.TLS — encrypted transport. Making a context is the
     charged act; tls_connect / tls_accept run over a Socket the caller already
     holds (its open was checked), and reads, writes and cleanup on the
     resulting TlsConn charge nothing. *)
  ("tls_client_ctx",        "IO.NetConnect.TLS");
  ("tls_server_ctx",        "IO.NetConnect.TLS");
  ("quic_connect",          "IO.NetConnect.TLS");
  (* IO.Registry — naming and finding actors by name (ocap phase 2, spec §6).
     A lookup turns a string into a Pid, which is a capability; registering a
     name can impersonate the actor that name stands for; listing reveals
     every name. *)
  ("actor_register",        "IO.Registry");
  ("actor_unregister",      "IO.Registry");
  ("actor_whereis",         "IO.Registry");
  ("actor_registered",      "IO.Registry");
]

(** The checked stdlib operations that are no builtin's entry point (ocap
    phase 7, design §7, §21): the mints of the non-IO capabilities and the
    pid lookup, which once took the root [Cap(IO)] as a witness.  Each calls
    [Authority.check] on its kind; this charges a call of it to the code that
    makes it, so `main` must request the kind. *)
let witness_entry_caps : (string * string) list = [
  ("Actor.introspect",   "Actor.Introspect");
  ("Actor.pid_from_int", "Actor.Introspect");
  ("Actor.debug",        "Actor.Debug");
  ("Session.attach",     "IO.Cluster");
  ("ClusterNode.attach", "IO.Cluster");
  ("ClusterNode.start",  "IO.Cluster");
]

(** The qualified stdlib entry points of the gated rows ([Cap_ops.gated]:
    `File.write`, `System.now_ms`, `Task.async`, ...), each with its builtin's
    capability.  Since ocap phase 4 (Task 8) user code reaches those builtins
    only through these, so the per-function capability closures charge a call
    of one as they charge the builtin ([Typecheck_caps]: the closure tables
    only, never the diagnostic body scan). *)
let entry_cap_table : (string * string) list =
  List.concat_map (fun (builtin, entry) ->
      match List.assoc_opt builtin builtin_cap_table with
      | Some cap ->
        List.filter_map (fun e ->
            if String.contains e '.' then Some (e, cap) else None) entry
      | None -> [])
    March_caps.Cap_ops.gated
  @ witness_entry_caps

(** The names a module DECLARES directly (bare [DFn]s and top-level [DLet]
    [PatVar]s) — exactly the set that wins real name resolution over a global
    builtin of the same bare name at this module's scope (verified:
    interpreted and compiled, a module-level `fn`/`let` of the same name is
    what actually runs, never the builtin).

    Every capability-inference pass below is a raw SYNTACTIC scan
    ([March_ast.Calls.names_and_name_spans]) matching a call's NAME against
    [builtin_cap_table]/a derived banned-set, with no resolution awareness.
    Before this existed, EVERY one of them treated an ordinary function named
    `file_read`, `random_bytes`, `dns_resolve`, … — or a `cap pure`/
    `cap deterministic` module's own same-named helper — as a call to the
    capability-bearing builtin of that name, and (since Check 1b's severity
    flip, 2026-08-06) that is a hard, default-on compile ERROR demanding a
    capability the program never uses (specs/2026-08-09-cap-loose-ends-plan.md,
    Tier 0).

    Deliberately NOT extended to nested-module names (already immune — a
    nested module's qualified TIR/AST name, e.g. "Lib.file_read", never
    string-matches a bare table key) or to a parameter/local `let` shadowing
    a builtin WITHIN a function body: that is scope-dependent, so the
    capability passes get it from [March_ast.Calls.builtin_candidate_calls],
    which drops calls through locals while walking
    (specs/progress/2026-09-26-typecheck-cap-scan-local-shadow.md).

    ONE shared implementation rather than one per call site: this codebase
    has repeatedly been bitten by near-duplicate capability walks drifting
    apart (the "two-tables-drift" pattern) — [check_module_needs],
    [check_pure_module] and [check_deterministic_module] all consult this,
    rather than each re-deriving its own notion of "locally declared". *)
let locally_declared_names_of (decls : Ast.decl list) : (string, unit) Hashtbl.t =
  let tbl = Hashtbl.create 16 in
  List.iter (function
      (* STDLIB-SPAN declarations must NOT count as "locally declared":
         prelude is unwrapped into the ENTRY module's OWN flat [decls] list
         (see [check_module_needs]'s dedup-first-span comment, and
         [own_caps_of_this_module]'s identical trap), so without this filter
         prelude's `println`/`print`/etc. — sitting in the SAME [decls] this
         function scans for the entry module — were themselves treated as
         "locally declared", shadowing every entry-module call to `println`.
         Measured: a program with NO `needs` at all calling bare `println`
         WRONGLY TYPECHECKED (a corpus regression,
         reject/t40_migrate_state_does_io.march, caught by the corpus sweep
         after the naive first version of this function shipped — the OCaml
         unit tests for the shadowing fix all used the bare, no-stdlib
         [typecheck] helper and could not have caught it). *)
      | Ast.DFn (def, sp) when not (span_is_stdlib sp) ->
        Hashtbl.replace tbl def.Ast.fn_name.Ast.txt ()
      | Ast.DLet (_, b, sp) when not (span_is_stdlib sp) ->
        (match b.Ast.bind_pat with
         | Ast.PatVar n -> Hashtbl.replace tbl n.Ast.txt ()
         | _ -> ())
      | _ -> ())
    decls;
  tbl

(** [cap_subsumes parent child] — true if [parent] is an ancestor of (or equal to) [child].
    E.g., cap_subsumes "IO" "IO.FileRead" = true.
    See [March_caps.Cap_lattice.cap_subsumes]. *)
let cap_subsumes = March_caps.Cap_lattice.cap_subsumes

(** [same_package_namespace a b] — do two module paths belong to the same
    top-level namespace?  ["Conduit.RateLimiter"] and ["Conduit"] do; neither
    shares one with ["Compress.Gzip"].

    Used to decide whether a bare constructor reference is genuinely ambiguous.
    Exact current-module equality is too strict: a package that declares a type
    in `mod Pkg` and matches on its constructors from `mod Pkg.Sub` owns both
    sides, but the two module paths differ, so an unrelated stdlib type sharing
    the constructor name made the package's own code ambiguous against a type
    it never imported.  Measured on conduit, whose `RateLimiterBackend.Custom`
    collided with `Compress.Gzip.Level.Custom`. *)
(* Every module path that could carry the current code's package namespace.
   All three are consulted rather than the first non-empty, because which one
   holds it depends on how the code was reached:
     - a dotted top-level `mod Pkg.Sub` puts the whole path in current_module;
     - a nested `mod Sub` leaves only the bare name there, and the package name
       is in enclosing_package;
     - the multi-file check path wraps everything in a synthetic "LibCheck"
       module, which makes enclosing_package useless but leaves current_module
       correct.
   Consulting only one of them misses whichever shape it does not cover. *)
let local_module_paths env =
  List.filter (fun s -> s <> "")
    [ env.current_module; env.cap_qual_prefix; env.enclosing_package ]

let same_package_namespace (a : string) (b : string) : bool =
  let root p = match String.index_opt p '.' with
    | None -> p
    | Some i -> String.sub p 0 i
  in
  a <> "" && b <> "" && root a = root b

(** [cap_path_of_names names] joins AST name list to dot-string. *)
let cap_path_of_names names =
  String.concat "." (List.map (fun (n : Ast.name) -> n.txt) names)

(** [cap_paths_in_surface_ty ty] returns all Cap(X) paths referenced in [ty].

    Delegates to [Cap_surface_ty.caps_in_ty], which the desugarer's [derive
    Json] rejection uses too.  This was a private copy here until 2026-08-05;
    it now shares one exhaustive implementation, because a capability walk
    maintained in two places drifts, and a drifted capability walk is a silent
    hole rather than a visible bug.

    One behaviour change came with the move: the old copy skipped
    [Tagged(_, _)]'s arguments outright, to avoid mistaking the marker
    argument for a capability.  The shared walk recurses instead.  The marker
    is a nullary constructor whose name is not "Cap", so it still extracts
    nothing — while [Tagged(R, Cap(IO))], which the old copy could not see at
    all, is now found. *)
let cap_paths_in_surface_ty (ty : Ast.ty) : string list =
  March_caps.Cap_surface_ty.caps_in_ty ty

(* =================================================================
   §9b  Standard interfaces — Eq, Ord, Show, Hash
   These are pre-registered in every module so that builtin types
   (Int, Float, String, Bool) already satisfy the constraints and
   user code can write `impl Eq(MyType)` without re-declaring the
   interface.
   ================================================================= *)

(** Extract the unification-variable id from a fresh TVar. *)
let get_tvar_id = function
  | TVar r -> (match !r with Unbound (id, _) -> id | _ -> 0)
  | _ -> 0

(** Build an [Ast.interface_def] for a builtin interface with a single
    type parameter named "a". [methods] is a list of (method_name, surface_ty).
    Every method is bounded by `needs ()`: showing, comparing, ordering and
    hashing a value never perform I/O, so every impl is checked to be free of
    it (specs/plans/2026-11-02-interface-needs-bounds.md, decided 2026-11-02).
    The bound has no source span; [check_fn_bounds] reports at the impl. *)
let mk_builtin_iface name methods =
  let mk_n txt = { Ast.txt; span = Ast.dummy_span } in
  let mk_method (mname, mty) =
    { Ast.md_name = mk_n mname; md_ty = mty; md_default = None; md_needs = Some ([], Ast.dummy_span) }
  in
  { Ast.iface_name        = mk_n name;
    iface_param           = mk_n "a";
    iface_superclasses    = [];
    iface_assoc_types     = [];
    iface_methods         = List.map mk_method methods;
    iface_laws            = [] }

let _mk_n txt = { Ast.txt; span = Ast.dummy_span }

(** Pre-declared standard interfaces.  These are injected into every
    module's initial environment so users can write impls for them. *)
let builtin_interfaces : (string * Ast.interface_def) list =
  let av       = Ast.TyVar  { txt = "a";      span = Ast.dummy_span } in
  let bool_t   = Ast.TyCon  ({ txt = "Bool";   span = Ast.dummy_span }, []) in
  let int_t    = Ast.TyCon  ({ txt = "Int";    span = Ast.dummy_span }, []) in
  let string_t = Ast.TyCon  ({ txt = "String"; span = Ast.dummy_span }, []) in
  [
    ("Eq",   mk_builtin_iface "Eq" [
       ("eq",      Ast.TyArrow (av, Ast.TyArrow (av, bool_t)));
     ]);
    ("Ord",  mk_builtin_iface "Ord" [
       ("compare", Ast.TyArrow (av, Ast.TyArrow (av, int_t)));
     ]);
    ("Show", mk_builtin_iface "Show" [
       ("show",    Ast.TyArrow (av, string_t));
     ]);
    ("Hash", mk_builtin_iface "Hash" [
       ("hash",    Ast.TyArrow (av, int_t));
     ]);
  ]

(** Concrete type implementations for the standard interfaces.
    These ensure that Int/Float/String/Bool satisfy Eq, Ord, Show, Hash
    out of the box. *)
let builtin_impls : (string * ty) list =
  [ (* Eq *)
    ("Eq",   t_int);   ("Eq",   t_float); ("Eq",   t_string);
    ("Eq",   t_bool);  ("Eq",   t_unit);  ("Eq",   t_atom);
    (* Ord *)
    ("Ord",  t_int);   ("Ord",  t_float); ("Ord",  t_string);
    (* Show — Atom included so `show(:tag)` / `show` on an Atom-typed value
       typechecks (compiled backend lowers it to Show$Atom.show; the
       interpreter renders VAtom a as ":" ^ a).  Without this, a direct
       `show(a)` on a concretely-Atom-typed `a` failed with "Atom does not
       implement interface Show" in BOTH modes even though `println(a)`
       worked via the generic prelude path. *)
    ("Show", t_int);   ("Show", t_float); ("Show", t_string);
    ("Show", t_bool);  ("Show", t_unit);  ("Show", t_atom);
    (* Hash — Unit and Atom too (Hash$Unit/Hash$Atom in lower.ml), so they
       are Map/HashMap keys; tuples, List, Option and Result get theirs from
       the prelude's `impl Hash(...) when Hash(a)`. *)
    ("Hash", t_int);   ("Hash", t_float); ("Hash", t_string);
    ("Hash", t_bool);  ("Hash", t_unit);  ("Hash", t_atom);
  ]

(** Build a scheme [∀a. CInterface(iface, a) => mk_ty(a)] for a builtin
    interface method binding. *)
let mk_iface_method_scheme iface_name mk_ty =
  let a = fresh_var 0 in
  Poly ([get_tvar_id a], [CInterface (iface_name, a)], mk_ty a)

(** Method bindings for the standard interfaces.  These are added to
    every module's initial [vars] so that [eq], [compare], [show],
    and [hash] resolve as polymorphic functions at call sites.
    Both unqualified (eq) and qualified (Eq.eq) forms are registered
    so that [Eq.eq(x, y)] resolves via the EField module-path lookup. *)
let builtin_interface_bindings : (string * scheme) list =
  [ ("eq",      mk_iface_method_scheme "Eq"   (fun a -> TArrow (a, TArrow (a, t_bool))));
    ("compare", mk_iface_method_scheme "Ord"  (fun a -> TArrow (a, TArrow (a, t_int))));
    ("show",    mk_iface_method_scheme "Show" (fun a -> TArrow (a, t_string)));
    ("hash",    mk_iface_method_scheme "Hash" (fun a -> TArrow (a, t_int)));
    (* Qualified forms: Eq.eq, Ord.compare, Show.show, Hash.hash *)
    ("Eq.eq",      mk_iface_method_scheme "Eq"   (fun a -> TArrow (a, TArrow (a, t_bool))));
    ("Ord.compare",mk_iface_method_scheme "Ord"  (fun a -> TArrow (a, TArrow (a, t_int))));
    ("Show.show",  mk_iface_method_scheme "Show" (fun a -> TArrow (a, t_string)));
    ("Hash.hash",  mk_iface_method_scheme "Hash" (fun a -> TArrow (a, t_int)));
  ]

(** Built-in binary operator schemes.
    We use level-0 fresh vars for polymorphic ops — they will be
    properly instantiated each time [instantiate] is called. *)
let builtin_bindings : (string * scheme) list =
  (* Extract the id from a fresh TVar (always succeeds for fresh vars) *)
  let get_id = function
    | TVar r -> (match !r with Unbound (id, _) -> id | _ -> 0)
    | _ -> 0
  in
  (* ∀a. f(a) — unconstrained polymorphism *)
  let poly1 f =
    let a = fresh_var 0 in
    Poly ([get_id a], [], f a)
  in
  (* ∀a:Num. f(a) — a must be Int or Float *)
  let poly1_num f =
    let a = fresh_var 0 in
    Poly ([get_id a], [CNum a], f a)
  in
  (* ∀a:Add. f(a) — a must be Int, Float or Scope: [+] alone *)
  let poly1_add f =
    let a = fresh_var 0 in
    Poly ([get_id a], [CAdd a], f a)
  in
  (* ∀a:Ord. f(a) — a must be Int, Float, or String (legacy COrd path) *)
  let _poly1_ord f =
    let a = fresh_var 0 in
    Poly ([get_id a], [COrd a], f a)
  in
  (* ∀a:Iface. f(a) — a must implement the named interface *)
  let poly1_iface iname f =
    let a = fresh_var 0 in
    Poly ([get_id a], [CInterface (iname, a)], f a)
  in
  (* ∀a b. f(a, b) — two unconstrained type variables *)
  let poly2 f =
    let a = fresh_var 0 in
    let b = fresh_var 0 in
    Poly ([get_id a; get_id b], [], f a b)
  in
  (* ∀a b c. f(a, b, c) — three unconstrained type variables.  Underscored:
     no builtin needs three free vars since the vault_* group was retyped
     against [Vault(v)] (2026-08-14).  Kept because it is the obvious partner
     to poly1/poly2 for the next builtin that does. *)
  let _poly3 f =
    let a = fresh_var 0 in
    let b = fresh_var 0 in
    let c = fresh_var 0 in
    Poly ([get_id a; get_id b; get_id c], [], f a b c)
  in
  [
    (* Arithmetic: Num-constrained so they work on Int and Float *)
    ("+",  poly1_add (fun a -> TArrow (a, TArrow (a, a))));
    ("-",  poly1_num (fun a -> TArrow (a, TArrow (a, a))));
    ("*",  poly1_num (fun a -> TArrow (a, TArrow (a, a))));
    ("/",  poly1_num (fun a -> TArrow (a, TArrow (a, a))));
    ("%",  Mono (TArrow (t_int,    TArrow (t_int,    t_int))));
    ("negate", poly1_num (fun a -> TArrow (a, a)));
    (* Float-specific operators — always monomorphic *)
    ("+.", Mono (TArrow (t_float, TArrow (t_float, t_float))));
    ("-.", Mono (TArrow (t_float, TArrow (t_float, t_float))));
    ("*.", Mono (TArrow (t_float, TArrow (t_float, t_float))));
    ("/.", Mono (TArrow (t_float, TArrow (t_float, t_float))));
    (* Ordering comparisons: Ord interface-constrained (Int, Float, String) *)
    ("<",  poly1_iface "Ord" (fun a -> TArrow (a, TArrow (a, t_bool))));
    (">",  poly1_iface "Ord" (fun a -> TArrow (a, TArrow (a, t_bool))));
    ("<=", poly1_iface "Ord" (fun a -> TArrow (a, TArrow (a, t_bool))));
    (">=", poly1_iface "Ord" (fun a -> TArrow (a, TArrow (a, t_bool))));
    ("&&", Mono (TArrow (t_bool,   TArrow (t_bool,   t_bool))));
    ("||", Mono (TArrow (t_bool,   TArrow (t_bool,   t_bool))));
    (* Equality: Eq interface-constrained *)
    ("==", poly1_iface "Eq" (fun a -> TArrow (a, TArrow (a, t_bool))));
    ("!=", poly1_iface "Eq" (fun a -> TArrow (a, TArrow (a, t_bool))));
    ("++",             Mono (TArrow (t_string, TArrow (t_string, t_string))));
    ("print",          Mono (TArrow (t_string, t_unit)));
    ("println",        Mono (TArrow (t_string, t_unit)));
    (* print_line: a String and its newline in ONE write.  `println` is the
       polymorphic prelude wrapper and cannot be this — a module-level `fn`
       shadows the builtin of the same name, so [Prelude.println] was reaching
       the backend as two separate `print` calls and never touched
       `march_println` at all.  This is the name the wrapper's body calls to
       get there.  See stdlib/prelude.march. *)
    ("print_line",     Mono (TArrow (t_string, t_unit)));
    ("print_int",      Mono (TArrow (t_int,    t_unit)));
    ("print_float",    Mono (TArrow (t_float,  t_unit)));
    (* Tap bus: ∀a. a -> a  (sends value to tap bus, returns it unchanged) *)
    ("tap",            poly1 (fun a -> TArrow (a, a)));
    (* Property-testing primitive: ∀a. (Bool -> a) -> Result(a, String).
       Runs the thunk (a 1-arg lambda whose argument is ignored — used
       because the typechecker doesn't handle `() -> a` well in argument
       position), catching any runtime failure (assert, panic, match
       failure, division by zero, etc.) and returning Err(msg) on failure
       or Ok(result) on success. Call as `__try_call(fn _ -> body)`.
       The thunk must return Bool (not a generic `a`): the C runtime stores
       the Ok field in the uniform low-bit-tagged immediate representation,
       which would corrupt a heap pointer.  See __try_call in
       runtime/march_runtime.c. *)
    ("__try_call",     Mono
        (TArrow (TArrow (t_bool, t_bool), t_result t_bool t_string)));
    (* Value-carrying try: ∀a. (Bool -> a) -> Result(a, String).  Unlike
       __try_call, the thunk's result type is the type variable `a`, so the
       compiled thunk returns its value in the uniform representation (heap
       pointers raw, immediates low-bit-tagged).  __try_call_val stores that
       uniform value into the Ok field as-is — exactly how __try_call already
       stores the heap march_string into its Err field — so a heap result
       (e.g. a nested Result) round-trips without corruption.  Used by
       Depot.Transaction.run to guard a callback that returns Result(v, String).
       See __try_call_val in runtime/march_runtime.c. *)
    ("__try_call_val", poly1 (fun a ->
        TArrow (TArrow (t_bool, a), t_result a t_string)));
    (* An element of a List / Option / Result / tuple as its container's
       `Show` impl prints it (stdlib/prelude.march): [shown] is `show(x)`,
       returned quoted and escaped when [x] is a String and unchanged for
       every other type.  A builtin because only the backends can ask whether
       a value of a type variable is a String.  Stdlib-only. *)
    ("__show_elem", poly1 (fun a -> TArrow (a, TArrow (t_string, t_string))));
    ("int_to_string",  Mono (TArrow (t_int,    t_string)));
    ("float_to_string",Mono (TArrow (t_float,  t_string)));
    ("bool_to_string", Mono (TArrow (t_bool,   t_string)));
    ("string_to_int",   Mono (TArrow (t_string, t_option t_int)));
    ("string_to_float", Mono (TArrow (t_string, t_option t_float)));
    ("string_length",   Mono (TArrow (t_string, t_int)));
    ("string_to_codepoints",  Mono (TArrow (t_string, t_list t_int)));
    ("string_from_codepoint", Mono (TArrow (t_int, t_option t_string)));
    ("string_concat",  Mono (TArrow (t_string, TArrow (t_string, t_string))));
    ("read_line",      Mono (TArrow (t_unit,   t_string)));
    ("read_byte",      Mono (TArrow (t_unit,   t_int)));
    (* io_* aliases of the two above: same C function, same interpreter
       body; the IO module calls these because its own `read_line`/`read_byte`
       fns would shadow the bare names. *)
    ("io_read_line",   Mono (TArrow (t_unit,   t_string)));
    ("io_read_byte",   Mono (TArrow (t_unit,   t_int)));
    (* io_read_line_opt: None at end of input, so a blank line (Some(""))
       and EOF differ, which io_read_line's "" for both cannot say. *)
    ("io_read_line_opt", Mono (TArrow (t_unit, t_option t_string)));
    (* print_stderr: the String verbatim to stderr, NO newline appended
       (march_print_stderr and the interpreter agree; IO.warn adds its own). *)
    ("print_stderr",   Mono (TArrow (t_string, t_unit)));
    (* Signal.watch(code, handler): register a deferred handler for an OS
       signal; signal_unwatch(code) removes it. See stdlib/signal.march. *)
    ("signal_watch",   Mono (TArrow (t_int, TArrow (TArrow (t_unit, t_unit), t_unit))));
    ("signal_unwatch", Mono (TArrow (t_int, t_unit)));
    ("signal_raise_self", Mono (TArrow (t_int, t_unit)));
    ("not",            Mono (TArrow (t_bool,   t_bool)));
    (* List helpers: ∀a. ... *)
    (* Stable sorts behind Array.sort_by / RRB.Vec.sort_by and sort_by_key
       (runtime/march_runtime.c list_stable_sort_by / list_sort_by_int_key). *)
    ("list_stable_sort_by", poly1 (fun a ->
       TArrow (t_list a, TArrow (TArrow (a, TArrow (a, t_bool)), t_list a))));
    ("list_sort_by_int_key", poly1 (fun a ->
       TArrow (t_list a, TArrow (TArrow (a, t_int), t_list a))));
    ("head",   poly1 (fun a -> TArrow (t_list a, a)));
    ("tail",   poly1 (fun a -> TArrow (t_list a, t_list a)));
    ("is_nil", poly1 (fun a -> TArrow (t_list a, t_bool)));
    (* Generic to_string: ∀a. a -> String *)
    ("to_string", poly1 (fun a -> TArrow (a, t_string)));
    (* Record introspection builtins: ∀a b. fully polymorphic — runtime checks type *)
    ("record_keys",      poly1 (fun a -> TArrow (a, t_list t_string)));
    ("record_values",    poly2 (fun a b -> TArrow (a, t_list b)));
    ("record_entries",   poly2 (fun a b -> TArrow (a, t_list (TTuple [t_string; b]))));
    ("record_get",       poly2 (fun a b -> TArrow (a, TArrow (t_string, t_option b))));
    ("record_put",       poly2 (fun a b -> TArrow (a, TArrow (t_string, TArrow (b, a)))));
    ("record_has_key",   poly1 (fun a -> TArrow (a, TArrow (t_string, t_bool))));
    ("record_from_list", poly2 (fun a b -> TArrow (t_list (TTuple [t_string; a]), b)));
    (* Vault (in-memory key-value table) — raw C-runtime entry points backing
       the typed wrapper module [stdlib/vault.march] (`Vault.new`, `Vault.get`,
       …). The table handle is [Vault(v)], phantom in its ELEMENT type: the
       same [v] appears in [vault_set]'s value, [vault_get]'s result and
       [vault_update]'s function, so a table written at [Int] cannot be read
       at [Pid(_)]. Keys stay per-operation generic ([k]) because
       [vault_key_cstr] stringifies them — see the [Vault] entry in
       [builtin_types] for why there is no key parameter.

       The raw name operations are available to runtime-owned tables. The
       public Vault API uses [vault_acquire_typed] with a compiler-supplied
       element type, including reads and writes through string namespaces.

       Needed so a BARE call to one of these resolves at all. Before this they
       were simply UNBOUND — every call site (including inside
       [stdlib/vault.march] and [stdlib/config.march] themselves) hit "I
       cannot find `vault_get`", tolerated for years only because a
       diagnostic whose span lands in a stdlib file never reaches CLI output
       (see [bin/main.ml]'s `is_user_file` filter) and [TError] unifies
       permissively downstream. Surfaced by the vault-read capability test in
       test/test_caps.ml, which typechecks a bare `vault_get`/`vault_set`
       call directly (no stdlib loaded) and got "I cannot find" for BOTH,
       masking the real capability check either way.

       Return shapes mirror the actual [VBuiltin] cases in lib/eval/eval.ml. *)
    ("vault_new",          poly1 (fun v -> TArrow (t_string, t_vault v)));
    ("vault_whereis",      poly1 (fun v -> TArrow (t_string, t_option (t_vault v))));
    ("vault_acquire_typed", poly1 (fun v ->
        TArrow (t_string, TArrow (t_string, TArrow (t_int, t_result (t_option (t_vault v)) t_string)))));
    ("vault_set",          poly2 (fun k v -> TArrow (t_vault v, TArrow (k, TArrow (v, t_unit)))));
    ("vault_set_ttl",      poly2 (fun k v -> TArrow (t_vault v, TArrow (k, TArrow (v, TArrow (t_int, t_unit))))));
    ("vault_get",          poly2 (fun k v -> TArrow (t_vault v, TArrow (k, t_option v))));
    ("vault_drop",         poly2 (fun k v -> TArrow (t_vault v, TArrow (k, t_unit))));
    ("vault_update",       poly2 (fun k v -> TArrow (t_vault v, TArrow (k, TArrow (TArrow (v, v), t_unit)))));
    ("vault_put_new",      poly2 (fun k v -> TArrow (t_vault v, TArrow (k, TArrow (v, TArrow (t_int, t_bool))))));
    (* [incr] and [push_capped] pin the element type the way the C runtime
       actually treats it: [march_vault_incr] reads/writes an Int cell, and
       [march_vault_push_capped] a List cell. Typing them against a table of
       any [v] would keep exactly the erasure this parameter exists to remove. *)
    ("vault_incr",         poly1 (fun k -> TArrow (t_vault t_int, TArrow (k, TArrow (t_int, t_int)))));
    ("vault_push_capped",  poly2 (fun k e -> TArrow (t_vault (t_list e), TArrow (k, TArrow (e, TArrow (t_int, t_unit))))));
    (* Keys come back STRINGIFIED — [vault_keys] returns what
       [vault_key_cstr] wrote, never the original key value, so [List(String)]
       is the honest type. The old [t -> List(k)] let `Vault.keys(t)` be read
       back at the caller's key type, a second erasure in the same module. *)
    ("vault_keys",         poly1 (fun v -> TArrow (t_vault v, t_list t_string)));
    ("vault_size",         poly1 (fun v -> TArrow (t_vault v, t_int)));
    ("vault_ns_set",       poly2 (fun k v -> TArrow (t_string, TArrow (k, TArrow (v, t_unit)))));
    ("vault_ns_get",       poly2 (fun k v -> TArrow (t_string, TArrow (k, t_option v))));
    ("vault_ns_drop",      poly1 (fun k -> TArrow (t_string, TArrow (k, t_unit))));
    (* [vault_reap] hands back the values [k]'s shard stopped holding, and
       [vault_close] every value a retired table held, as a [List(v)] the
       caller owns: the C runtime cannot release a type-erased value deeply,
       so Vault's wrappers drop these at their static type
       (specs/progress/2026-10-01-session-node-vault-tables-leak.md). *)
    ("vault_reap",         poly2 (fun k v -> TArrow (t_vault v, TArrow (k, t_list v))));
    ("vault_close",        poly1 (fun v -> TArrow (t_vault v, t_list v)));
    (* Generic to_json/from_json: fully polymorphic — runtime dispatches via impl_tbl.
       ∀a b. a -> b  — this avoids shadowing when multiple types derive Json. *)
    ("to_json",   poly2 (fun a b -> TArrow (a, b)));
    ("from_json",  poly2 (fun a b -> TArrow (a, b)));
    (* from_json_events: same rationale as from_json above (Task 7 / Phase
       B) -- a second, event-consuming decoder derived per record type,
       bound as a plain (non-impl_tbl-dispatched) name per derive so
       multiple types deriving Json in one module can each define it
       without colliding with the polymorphic scheme registered here. *)
    ("from_json_events", poly2 (fun a b -> TArrow (a, b)));
    (* Actor builtins *)
    ("kill",     poly1 (fun a -> TArrow (TCon ("Pid", [a]), t_unit)));
    (* Graceful stop: drains the mailbox, then dies normally. Returns whether
       the actor was live and is now stopping, so a caller can tell "I stopped
       it" from "it was already gone". *)
    ("actor_stop", poly1 (fun a -> TArrow (TCon ("Pid", [a]), TArrow (t_int, t_bool))));
    ("actor_is_draining", poly1 (fun a -> TArrow (TCon ("Pid", [a]), t_bool)));
    (* Process enumeration: every live actor's pid index, ascending. Returns
       Ints rather than Pids so the result carries no actor references —
       Actor.list() maps pid_of_int over it. *)
    ("actor_pid_indices", Mono (TArrow (t_unit, TCon ("List", [t_int]))));
    ("is_alive", poly1 (fun a -> TArrow (TCon ("Pid", [a]), t_bool)));
    ("actor_get_int", poly1 (fun a -> TArrow (TCon ("Pid", [a]), TArrow (t_int, t_int))));
    (* Int primitives *)
    ("int_abs",         Mono (TArrow (t_int,   t_int)));
    ("int_pow",         Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    (* Modulo-2^63 arithmetic, for hashes and checksums: `+ - *` panic on
       overflow (type-system.md, "Int width and overflow"). *)
    ("int_wrapping_add", Mono (TArrow (t_int,  TArrow (t_int, t_int))));
    ("int_wrapping_sub", Mono (TArrow (t_int,  TArrow (t_int, t_int))));
    ("int_wrapping_mul", Mono (TArrow (t_int,  TArrow (t_int, t_int))));
    ("int_div",         Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_mod",         Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_div_euclid",  Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_mod_euclid",  Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_div_floor",   Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_mod_floor",   Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_to_float",    Mono (TArrow (t_int,   t_float)));
    ("int_max_value",   Mono (TArrow (t_unit,  t_int)));
    ("int_min_value",   Mono (TArrow (t_unit,  t_int)));
    (* Int bitwise primitives *)
    ("int_and",         Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_or",          Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_xor",         Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_not",         Mono (TArrow (t_int,   t_int)));
    ("int_shl",         Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_shr",         Mono (TArrow (t_int,   TArrow (t_int, t_int))));
    ("int_popcount",    Mono (TArrow (t_int,   t_int)));
    (* Float primitives *)
    ("float_abs",       Mono (TArrow (t_float, t_float)));
    ("float_floor",     Mono (TArrow (t_float, t_int)));
    ("float_ceil",      Mono (TArrow (t_float, t_int)));
    ("float_round",     Mono (TArrow (t_float, t_int)));
    ("float_truncate",  Mono (TArrow (t_float, t_int)));
    ("float_to_int",    Mono (TArrow (t_float, t_int)));
    ("float_is_nan",    Mono (TArrow (t_float, t_bool)));
    ("float_is_infinite",Mono (TArrow (t_float, t_bool)));
    ("float_infinity",  Mono (TArrow (t_unit,  t_float)));
    ("float_neg_infinity",Mono (TArrow (t_unit, t_float)));
    ("float_nan",       Mono (TArrow (t_unit,  t_float)));
    ("float_epsilon",   Mono (TArrow (t_unit,  t_float)));
    ("unix_time",       Mono (TArrow (t_unit,  t_float)));
    ("unix_time_ms",    Mono (TArrow (t_unit,  t_int)));
    (* ocap phase 1: the run-time capability check point
       (runtime/march_extras.c). Stdlib-only; user code calls Authority.check.
       Not capability operations themselves, so not in builtin_cap_table. *)
    ("cap_check_raw",   Mono (TArrow (t_string, TArrow (t_string, t_int))));
    ("gpu_dispatch_check_raw", Mono (TArrow (t_unit, t_int)));
    ("gpu_readback_check_raw", Mono (TArrow (t_unit, t_int)));
    (* ocap phase 4: the per-green-thread authority slot and the launch
       layers (runtime/march_runtime.c; stdlib/authority.march declares
       Layer). A CapAuthRef is a saved slot value: an erased pointer to the
       slot's layer list, NULL when the slot is empty, generic RC only. *)
    ("cap_layers",      Mono (TArrow (t_unit, t_list (TCon ("Authority.Layer", [])))));
    ("cap_set_launch",  Mono (TArrow (t_list (TCon ("Authority.Layer", [])), t_unit)));
    ("cap_save",        Mono (TArrow (t_unit, TCon ("CapAuthRef", []))));
    ("cap_restore",     Mono (TArrow (TCon ("CapAuthRef", []), t_unit)));
    ("cap_push",        Mono (TArrow (TCon ("Authority.Layer", []), TCon ("CapAuthRef", []))));
    ("cap_enter",       Mono (TArrow (TCon ("CapAuthRef", []), TCon ("CapAuthRef", []))));
    ("cap_grant_text",  Mono (TArrow (t_unit, t_string)));
    (* The current directory, read by Authority.check_layers to resolve a
       relative path target. Not process_cwd: that is an IO.Process
       operation, and charging it would charge every checked operation. *)
    ("cap_cwd",         Mono (TArrow (t_unit, t_string)));
    ("cap_realpath",    Mono (TArrow (t_string, t_string)));
    (* Authority.launch_init's launch error: writes the text verbatim to fd 2
       and exits with status 2; never returns. Unit is what its one call
       site (a `()`-typed helper) needs. Not process_exit / print_stderr:
       those are capability operations and their symbols are attributed. *)
    ("cap_launch_fail", Mono (TArrow (t_string, t_unit)));
    (* ocap phase 7: the mock registry (runtime/march_runtime.c). A `mock`
       block registers its handler record and names it in its authority
       layer, ByMock(id); a test build's dispatch wrapper reads it back at
       its kind's dictionary type. Stdlib-only (and the generated wrappers). *)
    ("mock_register",   poly1 (fun a -> TArrow (a, t_int)));
    ("mock_lookup",     poly1 (fun a -> TArrow (t_int, a)));
    (* peak_rss_bytes: process self-inspection (peak resident set size, in
       bytes, on both platforms). Deliberately NOT in the capability table
       below — it performs no IO and observes nothing outside this process,
       so unlike unix_time (gated to IO.Clock right next to this entry) it
       needs no capability grant. Don't "fix" that by copying unix_time's
       cap-table entry. *)
    ("peak_rss_bytes",  Mono (TArrow (t_unit,  t_int)));
    (* live_allocs: net count of live March heap objects (march_alloc minus
       free-on-rc-zero). Same ambient, non-capability-gated rationale as
       peak_rss_bytes directly above — it reads one process-local counter and
       observes nothing outside this process. Unlike peak_rss_bytes it is
       exact and platform-independent (a plain atomic counter, no getrusage,
       no allocator or OS accounting in the path), which is why the RSS leak
       probes now assert on it instead. *)
    ("live_allocs",     Mono (TArrow (t_unit,  t_int)));
    (* vault_live_tables: Vault tables created and not yet freed. A leak
       gauge like live_allocs, and ambient for the same reason. *)
    ("vault_live_tables", Mono (TArrow (t_unit, t_int)));
    ("uuid_v7",         Mono (TArrow (t_unit,  t_string)));
    (* uuid_v4 is NOT a stale spelling of uuid_v7: both are live, distinct
       generators (march_uuid_v4 / the interpreter's /dev/urandom body), and
       UUID.v4 / UUID.v7 wrap one each.  Capability: IO.Random (table above). *)
    ("uuid_v4",         Mono (TArrow (t_unit,  t_string)));
    (* System introspection (stdlib/system.march).  All ambient, like
       peak_rss_bytes.  sys_uptime_ms (System.monotonic_time) and
       sys_uptime_ns (System.monotonic_ns) stay ambient
       too: each is process-relative elapsed time, not the wall clock
       unix_time_ms reads, and gating it would break every existing timing
       caller granted only IO.Console.  Ambient for `needs` only: `cap pure`
       and `cap deterministic` still ban it, directly and through any stdlib
       wrapper (Typecheck_modcaps.monotonic_clock_builtins, issue #1180).
       sys_os / sys_arch return a lowercase
       String ("macos", "aarch64", ...): the codegen row always said TString,
       and a String is what march_sys_os/march_sys_arch can build. *)
    ("sys_os",                  Mono (TArrow (t_unit, t_string)));
    ("sys_arch",                Mono (TArrow (t_unit, t_string)));
    ("sys_cpu_count",           Mono (TArrow (t_unit, t_int)));
    ("sys_cpu_load_milli",      Mono (TArrow (t_unit, t_int)));
    ("sys_mem_total_bytes",     Mono (TArrow (t_unit, t_int)));
    ("sys_mem_available_bytes", Mono (TArrow (t_unit, t_int)));
    ("sys_uptime_ms",           Mono (TArrow (t_unit, t_int)));
    ("sys_uptime_ns",           Mono (TArrow (t_unit, t_int)));
    ("march_version",           Mono (TArrow (t_unit, t_string)));
    ("uuid_v7_at",      Mono (TArrow (t_int,   t_string)));
    ("float_from_string",Mono (TArrow (t_string, t_option t_float)));
    ("float_to_string", Mono (TArrow (t_float,  t_string)));
    (* Math primitives *)
    ("math_sqrt",   Mono (TArrow (t_float, t_float)));
    ("math_cbrt",   Mono (TArrow (t_float, t_float)));
    ("math_pow",    Mono (TArrow (t_float, TArrow (t_float, t_float))));
    ("math_exp",    Mono (TArrow (t_float, t_float)));
    ("math_exp2",   Mono (TArrow (t_float, t_float)));
    ("math_log",    Mono (TArrow (t_float, t_float)));
    ("math_log2",   Mono (TArrow (t_float, t_float)));
    ("math_log10",  Mono (TArrow (t_float, t_float)));
    ("math_sin",    Mono (TArrow (t_float, t_float)));
    ("math_cos",    Mono (TArrow (t_float, t_float)));
    ("math_tan",    Mono (TArrow (t_float, t_float)));
    ("math_asin",   Mono (TArrow (t_float, t_float)));
    ("math_acos",   Mono (TArrow (t_float, t_float)));
    ("math_atan",   Mono (TArrow (t_float, t_float)));
    ("math_atan2",  Mono (TArrow (t_float, TArrow (t_float, t_float))));
    ("math_sinh",   Mono (TArrow (t_float, t_float)));
    ("math_cosh",   Mono (TArrow (t_float, t_float)));
    ("math_tanh",   Mono (TArrow (t_float, t_float)));
    (* String primitives *)
    ("string_is_empty",     Mono (TArrow (t_string, t_bool)));
    ("string_slice",        Mono (TArrow (t_string, TArrow (t_int, TArrow (t_int, t_string)))));
    ("string_contains",     Mono (TArrow (t_string, TArrow (t_string, t_bool))));
    ("string_starts_with",  Mono (TArrow (t_string, TArrow (t_string, t_bool))));
    ("string_ends_with",    Mono (TArrow (t_string, TArrow (t_string, t_bool))));
    ("string_index_of",     Mono (TArrow (t_string, TArrow (t_string, t_option t_int))));
    ("string_index_of_from", Mono (TArrow (t_string, TArrow (t_string, TArrow (t_int, t_option t_int)))));
    ("string_replace",      Mono (TArrow (t_string, TArrow (t_string, TArrow (t_string, t_string)))));
    ("string_replace_all",  Mono (TArrow (t_string, TArrow (t_string, TArrow (t_string, t_string)))));
    ("string_split",        Mono (TArrow (t_string, TArrow (t_string, t_list t_string))));
    ("string_concat3",      Mono (TArrow (t_string, TArrow (t_string, TArrow (t_string, t_string)))));
    (* string_concat_n is VARIADIC -- see [variadic_builtins].  The scheme
       registered here is the 4-argument instance, which is only what a
       non-application reference (say, passing the name as a value) would see;
       every real call site is typed from the table instead.  It is registered
       at all so that name resolution, arity diagnostics and the "unknown
       identifier" path behave like they do for any other builtin. *)
    ("string_concat_n",     Mono (TArrow (t_string, TArrow (t_string, TArrow (t_string, TArrow (t_string, t_string))))));
    ("string_join",         Mono (TArrow (t_list t_string, TArrow (t_string, t_string))));
    ("string_trim",         Mono (TArrow (t_string, t_string)));
    ("string_trim_start",   Mono (TArrow (t_string, t_string)));
    ("string_trim_end",     Mono (TArrow (t_string, t_string)));
    ("string_to_uppercase", Mono (TArrow (t_string, t_string)));
    ("string_to_lowercase", Mono (TArrow (t_string, t_string)));
    ("string_chars",        Mono (TArrow (t_string, t_list t_string)));
    ("string_from_chars",   Mono (TArrow (t_list t_string, t_string)));
    ("string_repeat",       Mono (TArrow (t_string, TArrow (t_int, t_string))));
    ("string_reverse",      Mono (TArrow (t_string, t_string)));
    (* json_quote_string: the JSON string literal for a String -- the quotes
       and the escapes Json.to_string writes, in one C pass (stdlib/json.march). *)
    ("json_quote_string",   Mono (TArrow (t_string, t_string)));
    (* json_parse_fast(s, max_depth): [v] when s is one JSON document the
       March parser accepts (at most max_depth levels), [] otherwise; the
       runtime's march_json_parse_fast.  Typed ∀a. ... -> List(a) because
       JsonValue is a stdlib type the checker does not know; only
       stdlib/json.march calls it, as List(JsonValue). *)
    ("json_parse_fast",     poly1 (fun a -> TArrow (t_string, TArrow (t_int, t_list a))));
    (* json_encode_value: Json.to_string's text for a JsonValue, in one C pass
       (runtime march_json_encode_value).  Typed ∀a. a -> String because
       JsonValue is a stdlib type the checker does not know; only
       stdlib/json.march calls it, always with a JsonValue. *)
    ("json_encode_value",   poly1 (fun a -> TArrow (a, t_string)));
    (* json_number_string: a JSON number's text -- an integral Float in Int
       range as an Int, any other finite one as JavaScript writes it (the
       shortest decimal that reads back exactly), NaN/infinities as null. *)
    ("json_number_string",  Mono (TArrow (t_float, t_string)));
    ("string_pad_left",     Mono (TArrow (t_string, TArrow (t_int, TArrow (t_string, t_string)))));
    ("string_pad_right",    Mono (TArrow (t_string, TArrow (t_int, TArrow (t_string, t_string)))));
    ("string_byte_length",  Mono (TArrow (t_string, t_int)));
    ("string_byte_at",      Mono (TArrow (t_string, TArrow (t_int, t_int))));
    ("string_split_first",   Mono (TArrow (t_string, TArrow (t_string, t_option (TTuple [t_string; t_string])))));
    ("string_grapheme_count",Mono (TArrow (t_string, t_int)));
    (* Char primitives — in March, a "char" is a single-char String *)
    ("char_is_alpha",        Mono (TArrow (t_string, t_bool)));
    ("char_is_digit",        Mono (TArrow (t_string, t_bool)));
    ("char_is_alphanumeric", Mono (TArrow (t_string, t_bool)));
    ("char_is_whitespace",   Mono (TArrow (t_string, t_bool)));
    ("char_is_uppercase",    Mono (TArrow (t_string, t_bool)));
    ("char_is_lowercase",    Mono (TArrow (t_string, t_bool)));
    ("char_to_uppercase",    Mono (TArrow (t_string, t_string)));
    ("char_to_lowercase",    Mono (TArrow (t_string, t_string)));
    ("char_to_int",          Mono (TArrow (t_string, t_int)));
    ("char_from_int",        Mono (TArrow (t_int, t_string)));
    (* Comparison primitives *)
    ("compare_int",    Mono (TArrow (t_int,    TArrow (t_int,    t_int))));
    ("compare_float",  Mono (TArrow (t_float,  TArrow (t_float,  t_int))));
    ("compare_string", Mono (TArrow (t_string, TArrow (t_string, t_int))));
    (* Diverging primitives *)
    ("panic",       poly1 (fun a -> TArrow (t_string, a)));
    ("panic_",      poly1 (fun a -> TArrow (t_string, a)));
    ("todo_",       poly1 (fun a -> TArrow (t_string, a)));
    ("unreachable_",poly1 (fun a -> TArrow (t_unit,   a)));
    (* Task builtins — thunks use fn x -> expr (single Int param, ignored).
       task_spawn calls the thunk with 0, wraps result in Task(a). *)
    ("task_spawn",         poly1 (fun a -> TArrow (TArrow (t_int, a), TCon ("Task", [a]))));
    ("task_await",         poly1 (fun a -> TArrow (TCon ("Task", [a]), t_result a t_string)));
    ("task_await_unwrap",  poly1 (fun a -> TArrow (TCon ("Task", [a]), a)));
    (* Non-blocking task_await: None while the task runs, else Some of what
       task_await would answer. *)
    ("task_poll",          poly1 (fun a -> TArrow (TCon ("Task", [a]), t_option (t_result a t_string))));
    ("task_yield",         Mono (TArrow (t_unit, t_unit)));
    ("task_spawn_steal",   poly1 (fun a -> TArrow (TCon ("WorkPool", []), TArrow (TArrow (t_int, a), TCon ("Task", [a])))));
    ("task_reductions",    Mono (TArrow (t_unit, t_int)));
    (* Zero-arg: pmap_threshold() parses as EApp(f,[]); infer_app returns the
       declared type directly, so declare as Mono Int (not TArrow unit Int). *)
    ("pmap_threshold",     Mono t_int);
    ("get_work_pool",      Mono (TCon ("WorkPool", [])));
    (* mint_cap: the gated proof-cap mint, [mint_cap()] (ocap phase 7b: it
       took the root [Cap(IO)] until that was retired).  The GATE
       (declaring-module + public fn, proof-cap target only) is enforced in the
       EApp special-case, not the scheme.  Runtime-erased (caps compile to
       null/VUnit). *)
    ("mint_cap",   poly1 (fun a -> TArrow (t_unit, TCon ("Cap", [a]))));
    (* cap_impl: attach a runtime DICTIONARY to a capability that declared one
       (`proof cap Live with Ops`).  The scheme is deliberately loose in the
       dictionary position — the dictionary's type is checked against the
       capability's declared `with` type by [check_cap_impl_sites], because the
       result cap is not pinned until later unification (typically the
       enclosing fn's return annotation), exactly as for [mint_cap].  The GATE
       (declaring-module + public fn; IO caps refused outside a --test build)
       lives in that sweep too, not in this scheme. *)
    ("cap_impl",   poly2 (fun a b ->
       TArrow (TCon ("Cap", [a]), TArrow (b, TCon ("Cap", [a])))));
    (* cap_dict: read a capability's dictionary back.  [Option], not the bare
       dictionary: [None] is "no dictionary — ambient/default implementation",
       which is every capability that has ever existed, so the read is total and
       the default path stays visible in the source.  The scheme here is only
       for bare references; an APPLICATION is typed by the [cap_dict] arm in
       [infer_expr], which resolves the result from the capability's declared
       `with` type and therefore needs the argument's type known at the site. *)
    ("cap_dict",   poly2 (fun a b -> TArrow (TCon ("Cap", [a]), t_option b)));
    (* cap_ops_empty: the all-None dictionary for a capability — the base a
       mock overrides one field of, `{ cap_ops_empty(c) with print_line: ... }`.
       March records unify EXACTLY (no width subtyping), so without a base every
       mock would have to spell out every operation of the capability.  Typed by
       the [cap_ops_empty] arm in [infer_expr], which resolves the record from
       the capability. *)
    ("cap_ops_empty", poly2 (fun a b -> TArrow (TCon ("Cap", [a]), b)));
    (* Phase 1: Monitor/link builtins *)
    ("monitor",      poly2 (fun a b -> TArrow (TCon ("Pid", [a]), TArrow (TCon ("Pid", [b]), t_int))));
    ("demonitor",    Mono (TArrow (t_int, t_unit)));
    ("mailbox_size", poly1 (fun a -> TArrow (TCon ("Pid", [a]), t_int)));
    (* mailbox_size plus the messages an Actor.call the actor is blocked in
       holds off its mailbox: the work waiting for it. *)
    ("mailbox_backlog", poly1 (fun a -> TArrow (TCon ("Pid", [a]), t_int)));
    (* Observe plan R4: ask an actor for its rendered state (stdlib-only;
       Actor.inspect_state is the API).  Err is "self", "dead", "timeout",
       "busy" or the answerer's reason. *)
    ("actor_inspect", poly1 (fun a ->
         TArrow (TCon ("Pid", [a]), TArrow (t_int, TCon ("Result", [t_string; t_string])))));
    (* Task 6: scheduler observability — raw stat read by index. *)
    ("sched_stat",   Mono (TArrow (t_int, t_int)));
    (* The observe socket's reply to one request line, answered in-process
       (stdlib-only: Recon is the API; specs/plans/2026-09-28-observe-recon-shell-plan.md R3). *)
    ("observe_query", Mono (TArrow (t_string, t_string)));
    (* Counts one remote send (Node.send) in the caller's msgs_out. *)
    ("observe_count_send", Mono (TArrow (t_unit, t_unit)));
    (* Task 9: bind a mailbox capacity + overflow policy to an actor. *)
    ("actor_set_mailbox_limit", poly1 (fun a -> TArrow (TCon ("Pid", [a]), TArrow (t_int, TArrow (t_int, t_unit)))));
    (* Phase 4: Actor state introspection — reads a named field from actor
       state.  Int-only: the result used to be a free `Option(b)`, an
       unchecked cast that read any field as any type (a pid stored as an Int
       read back as a `Pid` and sent to was a SIGBUS compiled).  Both backends
       now return Some only for an immediate (Int/Bool/Unit/Atom) field and
       None for any other, so the result can never be a disguised pointer
       (specs/progress/2026-09-25-dd-review-get-actor-field-unchecked-cast.md). *)
    ("get_actor_field", poly1 (fun a -> TArrow (TCon ("Pid", [a]), TArrow (t_string, t_option t_int))));
    (* Phase 4: Flush the async message queue — runs all pending handlers *)
    ("run_until_idle", Mono (TArrow (t_unit, t_unit)));
    (* Phase 6a: Register a cleanup resource with an actor — called on kill/crash *)
    ("register_resource", poly1 (fun a -> TArrow (TCon ("Pid", [a]),
        TArrow (t_string, TArrow (TArrow (t_unit, t_unit), t_unit)))));
    (* Phase 6b: Register a linear value with an actor; Drop impl resolved at runtime *)
    ("own", poly2 (fun a b -> TArrow (TCon ("Pid", [a]), TArrow (b, t_unit))));
    (* Named registry (Task 4): register/unregister/whereis/registered over the
       runtime-owned name table. No capability — the runtime owns the table,
       so no March-level naming call happens. Arg order matches monitor/kill
       (pid first). *)
    ("actor_register",   poly1 (fun a -> TArrow (TCon ("Pid", [a]), TArrow (t_string, t_bool))));
    (* Cross-node monitors: record that (watcher_node, watcher_pid), reached
       through the control connection [fd], watches local actor [target_pid];
       the runtime writes MONITOR_FIRE on [fd] when it dies. *)
    ("dist_monitor_register", Mono (TArrow (t_int, TArrow (t_string, TArrow (t_int, TArrow (t_int, t_unit))))));
    (* The reason a local actor (by spawn index) died: Some((tag, message))
       with the wire's tags (0 Normal, 1 Killed, 2 Crash), None while it is
       alive or unknown. By INDEX, so a monitor request for a pid whose
       record is already freed never touches the record. *)
    ("actor_terminal_reason", Mono (TArrow (t_int, t_option (TTuple [t_int; t_string]))));
    (* At-least-once fires: every MONITOR_FIRE written and not yet acked, as
       (target_pid, (watcher_node, (watcher_pid, (reason_tag, reason_msg))))
       for the March-side resend; the ack that forgets one. *)
    ("dist_monitor_pending", Mono (TArrow (t_unit, TCon ("List", [TTuple [t_int; TTuple [t_string; TTuple [t_int; TTuple [t_int; t_string]]]]]))));
    ("dist_monitor_ack",     Mono (TArrow (t_int, TArrow (t_int, t_unit))));
    (* SWIM declared the watcher node dead: drop its watchers and pending
       fires; returns how many. Nothing is written. *)
    ("dist_monitor_forget_node", Mono (TArrow (t_string, t_int)));
    ("actor_unregister", Mono (TArrow (t_string, t_bool)));
    ("actor_whereis",    poly1 (fun a -> TArrow (t_string, TCon ("Option", [TCon ("Pid", [a])]))));
    ("actor_registered", Mono (TArrow (t_unit, TCon ("List", [t_string]))));
    ("epoch_hold", Mono (TArrow (t_unit, t_unit)));
    ("epoch_release", Mono (TArrow (t_unit, t_unit)));
    ("epoch_draining", Mono (TArrow (t_unit, t_bool)));
    ("epoch_drain", Mono (TArrow (t_int, TArrow (t_int, t_unit))));
    ("epoch_hold_next_spawn", Mono (TArrow (t_unit, t_unit)));
    ("epoch_holds", Mono (TArrow (t_unit, t_int)));
    ("reload_request", Mono (TArrow (t_string, t_string)));
    ("delivery_origin_set", Mono (TArrow (t_int, TArrow (t_int, t_unit))));
    ("delivery_origin_clear", Mono (TArrow (t_unit, t_unit)));
    ("delivery_failed_watch",
     Mono (TArrow (TArrow (t_int, TArrow (t_int, TArrow (t_string, t_unit))), t_unit)));
    (* Phase 3: Epoch-based capability builtins *)
    (* [ActorCap], NOT [Cap] (2026-08-06).  These are process capabilities —
       a revocable, epoch-checked reference to a live actor, represented at run
       time as [VCap (pid, epoch)] and consumed by [send_checked] /
       [revoke_cap] / [is_cap_valid].  An IO capability is a different thing
       entirely: [VUnit], fully erased, governed by [needs] and the lattice.

       They shared the [Cap] constructor until 2026-08-06 and therefore
       UNIFIED, which meant [get_cap]'s unconstrained [a] could bind to [IO]
       and hand a module the root capability it was never granted — defeating
       R2 in two lines with no actor declared.  See the R8 audit
       (specs/2026-08-06-r8-runtime-hatch-audit.md) and reject/t158.

       Splitting the constructor rather than sweeping [get_cap]'s sites is
       deliberate: a sweep patches one symptom, while the conflation would keep
       producing them for every future builtin returning [Cap(a)].

       A consequence worth naming: [ActorCap] is invisible to [needs], because
       [Cap_surface_ty.caps_in_ty] matches [Cap].  That is correct — a process
       capability is not IO authority and never should have required a
       declaration. *)
    ("get_cap",      poly1 (fun a -> TArrow (TCon ("Pid", [a]), TCon ("Option", [TCon ("ActorCap", [a])]))));
    (* [ActorCap]'s parameter is the actor's STATE type (it flows from
       get_cap : Pid(a) -> Option(ActorCap(a)) and, since spawn returns
       Pid[state], is the concrete state record); the MESSAGE argument is an
       unrelated constructor type — a distinct variable.  Tying both to `a`
       only ever typechecked while spawn yielded Pid[<fresh>]. *)
    ("send_checked", poly2 (fun a b -> TArrow (TCon ("ActorCap", [a]), TArrow (b, t_atom))));
    ("revoke_cap",   poly1 (fun a -> TArrow (TCon ("ActorCap", [a]), t_atom)));
    ("is_cap_valid", poly1 (fun a -> TArrow (TCon ("ActorCap", [a]), t_bool)));
    (* Utility: convert Int to Pid (unsafe but needed for supervisor state fields) *)
    ("pid_of_int",   poly1 (fun a -> TArrow (t_int, TCon ("Pid", [a]))));
    (* The inverse: the spawn index a Pid displays as ("Pid(N)"), so a
       GlobalPid for a local actor can be built without parsing to_string. *)
    ("pid_to_int",   poly1 (fun a -> TArrow (TCon ("Pid", [a]), t_int)));
    (* Phase 5: task_spawn_link(f, pid) — like task_spawn, but the task fails
       if the linked actor [pid] is (or becomes) dead.  Two arguments, as the
       interpreter (its only implementation) takes them; this was a one-argument
       type until 2026-09-24, so no typechecked program could call it at all.
       Interpreter-only: a compiled call is rejected at lowering
       (Lower_expr.interpreter_only_builtin_reasons). *)
    ("task_spawn_link",
     poly2 (fun a b -> TArrow (TArrow (t_int, a),
                               TArrow (TCon ("Pid", [b]), TCon ("Task", [a])))));
    (* Phase 5B: cancellation token builtins.
       task_cancel_token_new() is zero-arg: EApp(f,[]) → infer_app returns type
       directly (see infer_app: | [], t -> t), so declare as Mono CancelToken,
       not as TArrow(t_unit, CancelToken). *)
    ("task_cancel_token_new",  Mono (TCon ("CancelToken", [])));
    ("task_cancel",            Mono (TArrow (TCon ("CancelToken", []), t_unit)));
    ("task_is_cancelled",      Mono (TArrow (TCon ("CancelToken", []), t_bool)));
    ("task_spawn_with_cancel", poly1 (fun a ->
        TArrow (TArrow (t_int, a),
        TArrow (TCon ("CancelToken", []),
                TCon ("Task", [a])))));
    ("task_cancel_by_id",      poly1 (fun a -> TArrow (TCon ("Task", [a]), t_unit)));
    (* File I/O builtins.
       The error/stat types are spelled BARE (`FileError`, `FileStat`) on
       purpose: March has one global type namespace and a type declared inside
       a module (`ptype FileError` in `mod File`) has its bare name as its
       canonical identity — a qualified annotation `File.FileError`
       canonicalizes to it (see the TyCon arm of Typecheck_unify.surface_ty).
       What used to break `Err(File.NotFound(p))` against these results was
       the qualified-constructor path minting a QUALIFIED `ci_type`
       (`File.FileError`), fixed in Typecheck_env.load_module_into_env.
       specs/2026-09-11-correctness-fixes-design.md §2 (whose "qualify the
       tables" choice was wrong for this reason).
       All of these fail with a concrete `File.FileError` value at runtime
       (see eval.ml's file_error_of_unix/file_error_of_sys) — never an
       arbitrary caller-chosen type — so the error type is Mono, not a
       polymorphic `e`.  Registering it as poly1 previously let a caller
       declare an incompatible Result(_, T) and typecheck with zero errors,
       then panic the moment the bound error value was used as T. *)
    ("file_exists",     Mono (TArrow (t_string, t_bool)));
    ("file_read",       Mono (TArrow (t_string, t_result t_string (TCon ("FileError", [])))));
    ("file_write",      Mono (TArrow (t_string, TArrow (t_string, t_result t_unit (TCon ("FileError", []))))));
    ("file_append",     Mono (TArrow (t_string, TArrow (t_string, t_result t_unit (TCon ("FileError", []))))));
    ("file_append_sync", Mono (TArrow (t_string, TArrow (t_string, t_result t_unit (TCon ("FileError", []))))));
    ("file_delete",     Mono (TArrow (t_string, t_result t_unit (TCon ("FileError", [])))));
    (* file_symlink(target, path): make `path` a symbolic link to `target`,
       in the order of `ln -s`.  The path is argument 1: Path_ops and
       Mock_target say so.
       file_read_link(path): the target as it is written in the link.
       file_real_path(path): the path with every link resolved. *)
    ("file_symlink",    Mono (TArrow (t_string, TArrow (t_string, t_result t_unit (TCon ("FileError", []))))));
    ("file_read_link",  Mono (TArrow (t_string, t_result t_string (TCon ("FileError", [])))));
    ("file_real_path",  Mono (TArrow (t_string, t_result t_string (TCon ("FileError", [])))));
    ("file_copy",       Mono (TArrow (t_string, TArrow (t_string, t_result t_unit (TCon ("FileError", []))))));
    ("file_rename",     Mono (TArrow (t_string, TArrow (t_string, t_result t_unit (TCon ("FileError", []))))));
    ("file_stat",       Mono (TArrow (t_string, t_result (TCon ("FileStat", [])) (TCon ("FileError", [])))));
    ("file_open",       Mono (TArrow (t_string, t_result t_int (TCon ("FileError", [])))));
    (* file_open_write(path, mode): mode 0 truncates, 1 appends; creates the
       file (0644). file_write_handle(fd, data); file_seek(fd, offset) seeks
       to an absolute offset and returns it. Raw handles: File.open_write /
       File.write_to / File.seek wrap them in a File.Handle box. *)
    ("file_open_write", Mono (TArrow (t_string, TArrow (t_int, t_result t_int (TCon ("FileError", []))))));
    ("file_write_handle", Mono (TArrow (t_int, TArrow (t_string, t_result t_unit (TCon ("FileError", []))))));
    ("file_seek",       Mono (TArrow (t_int, TArrow (t_int, t_result t_int (TCon ("FileError", []))))));
    (* file_flush(fd) writes a write stream's buffered bytes out and reports
       the failure File.close would otherwise lose; Ok(()) on a read stream. *)
    ("file_flush",      Mono (TArrow (t_int, t_result t_unit (TCon ("FileError", [])))));
    (* File.Dir (ocap phase 2): dir_open(path) / dir_open_write(path) open a
       directory (O_DIRECTORY) and return its raw fd; file_open_at(dirfd, rel,
       flags) opens rel beneath it (flags 0 read, 1 truncate, 2 append) as a
       file handle; dir_list_at(dirfd, rel) lists rel beneath it ("" is the
       directory itself), sorted. A path that leaves the directory is
       Err(Escapes(rel)). runtime/march_file_beneath.c. *)
    ("dir_open",        Mono (TArrow (t_string, t_result t_int (TCon ("FileError", [])))));
    ("dir_open_write",  Mono (TArrow (t_string, t_result t_int (TCon ("FileError", [])))));
    ("file_open_at",    Mono (TArrow (t_int, TArrow (t_string, TArrow (t_int, t_result t_int (TCon ("FileError", [])))))));
    ("dir_list_at",     Mono (TArrow (t_int, TArrow (t_string, t_result (t_list t_string) (TCon ("FileError", []))))));
    ("file_read_line",  Mono (TArrow (t_int, t_option t_string)));
    ("file_read_chunk", Mono (TArrow (t_int, TArrow (t_int, t_option t_string))));
    (* file_close returns :ok on both backends (it was declared Unit while
       the interpreter returned :ok and compiled C a heap Ok(()) cell). *)
    ("file_close",      Mono (TArrow (t_int, t_atom)));
    (* Structured cleanup: try_finally(action: () -> a, cleanup: () -> b) : a.
       Both callbacks take one DUMMY argument, which they must ignore (every
       caller writes `fn _ -> ...`): the interpreter passes `()`, the compiled
       runtime (march_try_finally) passes a placeholder word. The argument
       used to be declared `Int`, which matched neither backend and made
       a thunk annotated `() -> a` (Logger.with_scope's) a type error that
       the stdlib diagnostic filter hid. *)
    ("try_finally",
      poly2 (fun a b -> TArrow (TArrow (t_unit, a),
                                TArrow (TArrow (t_unit, b), a))));
    (* CSV builtins — csv_next_row returns CsvRow (declared in csv.march).
       The TIR registers user ptypes under their module-qualified name
       ("Csv.CsvRow"), so this MUST match that qualification: a bare
       "CsvRow" here makes Repr.niche_repr_of_concrete's find_variant miss
       the type definition and silently fall back to Boxed, even though
       CsvRow is niche-shaped (CsvEof nullary + Row single-payload). Under
       Boxed the compiled match reads a heap object's tag byte, but the C
       runtime returns raw NULL for EOF (a Niche-only convention) — so every
       row is misread against an uninitialized tag.
       The typechecker itself sees the BARE `CsvRow` (so the result unifies
       with csv.march's own `CsvEof`/`Row`): the EVar arm canonicalizes every
       [qualified_type_builtins] entry, and [Lower_state.ty_of_expr] restores
       this qualified spelling for the TIR. *)
    (* csv_open's error is always a concrete Csv.CsvError value at runtime
       (see eval.ml's csv_open_impl) — Mono, not a polymorphic `e`. CsvError
       isn't niche-shaped (both variants carry a payload) so, unlike CsvRow
       above, the bare name is fine here. *)
    ("csv_open",     Mono (TArrow (t_string, TArrow (t_string, TArrow (t_atom, t_result t_int (TCon ("CsvError", [])))))));
    ("csv_next_row", Mono (TArrow (t_int, TCon ("Csv.CsvRow", []))));
    ("csv_close",    Mono (TArrow (t_int, t_atom)));
    (* Handle-box primitives (ocap phase 2, Task 2 of
       specs/plans/2026-11-10-ocap-p2-handles-plan.md; runtime/march_handle.c).
       Stdlib-only ([Typecheck_env.stdlib_only]): the stdlib wraps each raw
       descriptor in a box of one of the handle types below and annotates the
       result, so the box's type is the caller's [a]. Kinds are small ints
       (1 FILE .. 9 PROCESS). [handle_enter] returns the raw value and counts
       a use in flight, or -1 when the box is closed; [handle_leave] ends it. *)
    ("handle_new",       poly1 (fun a -> TArrow (t_int, TArrow (t_int, TArrow (t_int, a)))));
    ("handle_enter",     poly1 (fun a -> TArrow (a, TArrow (t_int, t_int))));
    ("handle_leave",     poly1 (fun a -> TArrow (a, t_unit)));
    ("handle_close",     poly1 (fun a -> TArrow (a, t_bool)));
    ("handle_detach",    poly1 (fun a -> TArrow (a, t_int)));
    ("handle_is_closed", poly1 (fun a -> TArrow (a, t_bool)));
    ("handle_aux",       poly1 (fun a -> TArrow (a, t_int)));
    (* TCP/HTTP transport builtins *)
    (* tcp_listen(port): binds+listens on port, returns Ok(listen_fd) or Err(reason) *)
    ("tcp_listen",              Mono (TArrow (t_int, t_result t_int t_string)));
    (* tcp_accept(listen_fd): blocks until a client connects, returns Ok(client_fd) or Err *)
    ("tcp_accept",              Mono (TArrow (t_int, t_result t_int t_string)));
    (* tcp_accept_timeout(listen_fd, timeout_ms): tcp_accept, or Err("tcp_accept: timed out")
       when no client connects within timeout_ms (<= 0 waits for ever) *)
    ("tcp_accept_timeout",      Mono (TArrow (t_int, TArrow (t_int, t_result t_int t_string))));
    (* tcp_local_port(fd): the local (bound) port of a socket — the OS-assigned
       one when listened on port 0. Returns Ok(port) or Err(reason). *)
    ("tcp_local_port",          Mono (TArrow (t_int, t_result t_int t_string)));
    (* tcp_connect/send_all/recv_all always fail with a String reason (see
       eval.ml and runtime/march_http.c) — Mono, matching tcp_listen/tcp_accept
       above rather than leaving the error type unconstrained. *)
    ("tcp_connect",             Mono (TArrow (t_string, TArrow (t_int, t_result t_int t_string))));
    (* tcp_connect_timeout(host, port, timeout_ms): the handshake bounded by
       timeout_ms (<= 0: unbounded); Err on a peer that never answers. *)
    ("tcp_connect_timeout",     Mono (TArrow (t_string, TArrow (t_int, TArrow (t_int, t_result t_int t_string)))));
    (* unix_connect(path): a socket on this machine that has a path. *)
    ("unix_connect",            Mono (TArrow (t_string, t_result t_int t_string)));
    ("tcp_send_all",            Mono (TArrow (t_int, TArrow (t_string, t_result t_unit t_string))));
    ("tcp_recv_all",            Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result t_string t_string)))));
    ("tcp_close",               Mono (TArrow (t_int, t_unit)));
    (* UDP datagrams: stdlib-only, reached through `Udp` (stdlib/udp.march,
       runtime/march_udp.c).  Addresses are opaque encoded Strings; packets
       are binary-safe Strings. *)
    ("udp_open",           Mono (TArrow (t_string, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result t_int t_string)))))));
    ("udp_resolve",        Mono (TArrow (t_string, TArrow (t_int, t_result t_string t_string))));
    ("udp_addr_to_string", Mono (TArrow (t_string, t_string)));
    ("udp_connect",        Mono (TArrow (t_int, TArrow (t_string, t_result t_unit t_string))));
    ("udp_close",          Mono (TArrow (t_int, t_unit)));
    ("udp_local_addr",     Mono (TArrow (t_int, t_result t_string t_string)));
    ("udp_stats",          Mono (TArrow (t_int, TTuple [t_int; t_int])));
    ("udp_send_batch",     Mono (TArrow (t_int, TArrow (t_string, TArrow (t_list t_string, t_result t_int t_string)))));
    ("udp_send_many",      Mono (TArrow (t_int, TArrow (t_list (TTuple [t_string; t_string]), t_result t_int t_string))));
    ("udp_recv_batch",     Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result (t_list (TTuple [t_string; t_string])) t_string))))));
    (* QUIC (runtime/march_quic.c, stdlib/quic.march).  An error is (kind, code, message). *)
    ("quic_listen", Mono (TArrow (t_string, TArrow (t_int, TArrow (t_string, TArrow (t_string, TArrow (t_int, TArrow (t_list t_string, TArrow (t_list t_int, t_result t_int (TTuple [t_int; t_int; t_string]))))))))));
    ("quic_connect", Mono (TArrow (t_string, TArrow (t_int, TArrow (t_int, TArrow (t_string, TArrow (t_list t_string, TArrow (t_list t_int, t_result t_int (TTuple [t_int; t_int; t_string])))))))));
    ("quic_accept", Mono (TArrow (t_int, TArrow (t_int, t_result t_int (TTuple [t_int; t_int; t_string])))));
    ("quic_local_port", Mono (TArrow (t_int, t_int)));
    ("quic_close_endpoint", Mono (TArrow (t_int, TArrow (t_int, t_unit))));
    ("quic_open", Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result t_int (TTuple [t_int; t_int; t_string]))))));
    ("quic_accept_stream", Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result t_int (TTuple [t_int; t_int; t_string]))))));
    ("quic_conn_info", Mono (TArrow (t_int, TTuple [t_string; t_string])));
    ("quic_stats", Mono (TArrow (t_int, t_list t_int)));
    ("quic_close", Mono (TArrow (t_int, TArrow (t_int, TArrow (t_string, t_unit)))));
    ("quic_write", Mono (TArrow (t_int, TArrow (t_string, TArrow (t_int, t_result t_unit (TTuple [t_int; t_int; t_string]))))));
    ("quic_finish", Mono (TArrow (t_int, t_result t_unit (TTuple [t_int; t_int; t_string]))));
    ("quic_reset", Mono (TArrow (t_int, TArrow (t_int, t_unit))));
    ("quic_read", Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result t_string (TTuple [t_int; t_int; t_string]))))));
    ("quic_stop", Mono (TArrow (t_int, TArrow (t_int, t_unit))));
    (* tcp_shutdown(fd): shutdown(SHUT_RDWR) without close -- wakes a reader parked on fd *)
    ("tcp_shutdown",            Mono (TArrow (t_int, t_unit)));
    (* sleep_ms(ms): park this green thread for ms, holding no scheduler thread *)
    ("sleep_ms",                Mono (TArrow (t_int, t_unit)));
    (* tcp_peer_addr(fd): numeric IP of the connected peer; "" when unavailable *)
    ("tcp_peer_addr",           Mono (TArrow (t_int, t_string)));
    ("dns_resolve",             Mono (TArrow (t_string, t_result (t_list t_string) t_string)));
    (* tcp_recv_exact(fd, n): reads exactly n bytes, returns Result(Bytes, String) *)
    ("tcp_recv_exact",          Mono (TArrow (t_int, TArrow (t_int, t_result (TCon ("Bytes", [])) t_string))));
    (* md5(s): returns 32-char lowercase hex digest *)
    ("md5",                     Mono (TArrow (t_string, t_string)));
    ("tcp_recv_http",           Mono (TArrow (t_int, TArrow (t_int, t_result t_string t_string))));
    ("tcp_recv_http_headers",   Mono (TArrow (t_int, t_result (TTuple [t_string; t_int; t_bool]) t_string)));
    ("tcp_recv_chunk",          Mono (TArrow (t_int, TArrow (t_int, t_result t_string t_string))));
    (* tcp_recv_chunk_timeout(fd, max_bytes, timeout_ms): one chunk, bounded by a
       per-call deadline.  Err("recv: timed out") when the peer stays silent. *)
    ("tcp_recv_chunk_timeout",  Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result t_string t_string)))));
    (* tcp_set_recv_timeout(fd, timeout_ms): SO_RCVTIMEO on fd, so later reads —
       including reads made through OpenSSL — fail instead of hanging. *)
    ("tcp_set_recv_timeout",    Mono (TArrow (t_int, TArrow (t_int, t_result t_unit t_string))));
    ("tcp_recv_chunked_frame",  Mono (TArrow (t_int, t_result t_string t_string)));
    (* Ok(None) is the cap expiring: the absence of an event, not an error. *)
    ("tcp_recv_timeout",        Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result (t_option t_string) t_string)))));
    (* http_serialize_request(method, host, path, query_opt, headers, body)
         -> Result(String, String): Err when a field would smuggle a second
       request (a CR/LF/space/control byte; lib/eval/http_request_check.ml). *)
    ("http_serialize_request",  Mono (TArrow (t_string, TArrow (t_string, TArrow (t_string,
        TArrow (t_option t_string, TArrow (t_list (TCon ("Header", [])), TArrow (t_string, t_result t_string t_string))))))));
    ("http_parse_response",     Mono (TArrow (t_string,
        t_result (TTuple [t_int; t_list (TCon ("Header", [])); t_string]) t_string)));
    (* http_fetch / http_fetch_available: JS-only fetch path used by
       HttpTransport.request (stdlib/http_transport.march).  On native builds
       http_fetch_available() always returns false (see runtime/march_http.c),
       so http_fetch itself is never actually invoked — the tcp_* socket path
       handles the request instead.  Both are registered here (Bool / a
       concrete Result(String,String)) so the call sites get a real static
       type instead of falling through llvm_emit's generic erased-type path,
       which expects a different (boxed) representation than a raw Bool. *)
    ("http_fetch_available",    Mono t_bool);
    ("http_fetch",              Mono (TArrow (t_string, TArrow (t_string,
        TArrow (t_string, TArrow (t_string, t_result t_string t_string))))));
    (* http_server_listen(port, max_conns, idle_timeout, pipeline_fn, release_fn)
       release_fn : Conn -> Unit is called by the C runtime on every handler
       result once its response bytes are written; its compiled body is the
       shape-aware drop (lib/tir/drop.ml) the runtime cannot do itself. *)
    ("http_server_listen",      poly1 (fun a -> TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (TArrow (a, a), TArrow (TArrow (a, t_unit), t_unit)))))));
    (* http_server_spawn_n(port, n, max_conns, idle_timeout, pipeline_fn, release_fn)
       -> Int (pid, or -1 when the child could not bind).  release_fn is the
       same per-result drop http_server_listen takes. *)
    ("http_server_spawn_n",     poly1 (fun a -> TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (TArrow (a, a), TArrow (TArrow (a, t_unit), t_int))))))));
    ("http_server_wait",        Mono (TArrow (t_int, t_unit)));
    (* http_server_bind_host(host) -> Unit: the IPv4 address later listens bind to *)
    ("http_server_bind_host",   Mono (TArrow (t_string, t_unit)));
    (* HTTPS (march_https.c). kind: 0 = cert/key file paths, 1 = PEM text. *)
    (* http_server_tls_configure(kind, a, b, poll_secs, wait_for_cert) -> Result(Int, String) *)
    ("http_server_tls_configure", Mono (TArrow (t_int, TArrow (t_string, TArrow (t_string, TArrow (t_int, TArrow (t_int, TCon ("Result", [t_int; t_string]))))))));
    (* http_server_set_timeouts(handshake_secs, header_secs, progress_secs) -> Unit *)
    ("http_server_set_timeouts",  Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_unit)))));
    (* http_server_set_max_request(bytes) -> Unit: the per-request size cap for the next listen *)
    ("http_server_set_max_request", Mono (TArrow (t_int, t_unit)));
    (* http_server_set_main_protocols(packed) -> Unit: the main listener's protocols for the next listen *)
    ("http_server_set_main_protocols", Mono (TArrow (t_int, t_unit)));
    (* http_server_set_http3(on) -> Unit: also serve HTTP/3 in the next listen; called before tls_configure *)
    ("http_server_set_http3", Mono (TArrow (t_int, t_unit)));
    (* http_server_reload_tls(kind, a, b) -> Result(Int, String) *)
    ("http_server_reload_tls",    Mono (TArrow (t_int, TArrow (t_string, TArrow (t_string, TCon ("Result", [t_int; t_string]))))));
    (* http_server_plain_listener(port, pipeline_fn) -> Unit: an extra plain-HTTP port for the next listen *)
    ("http_server_plain_listener", poly1 (fun a -> TArrow (t_int, TArrow (TArrow (a, a), t_unit))));
    (* http_server_add_listener(port, tls, protos, pipeline_fn) -> Unit: an extra
       listener for the next listen; tls 0/1, protos the packed ALPN list *)
    ("http_server_add_listener",
     poly1 (fun a -> TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (TArrow (a, a), t_unit))))));
    (* What the server recorded on a Conn's Socket: the client's numeric IP
       ("" when no server made the Socket), whether the connection runs over
       TLS, and its HTTP major version. *)
    ("http_conn_peer",            Mono (TArrow (TCon ("Socket", []), t_string)));
    ("http_conn_is_tls",          Mono (TArrow (TCon ("Socket", []), t_bool)));
    ("http_conn_version",         Mono (TArrow (TCon ("Socket", []), t_int)));
    ("http_send_early_hints", Mono (TArrow (TCon ("Socket", []), TArrow (t_list (TCon ("Header", [])), t_unit))));
    (* WebSocket builtins — WsFrame and SelectResult declared in websocket.march *)
    ("ws_recv",   Mono (TArrow (t_int, TCon ("WsFrame", []))));
    (* ws_send(box, v, frame) / ws_send_queued(box, v, frame): [box] is the
       WsSocket's Socket handle box, which owns the socket's send queue
       (runtime/march_http.c ws_sendq_t); [v] is the raw value handle_enter
       returned for it. *)
    ("ws_send",   Mono (TArrow (TCon ("Socket", []), TArrow (t_int, TArrow (TCon ("WsFrame", []), t_unit)))));
    ("ws_send_queued", Mono (TArrow (TCon ("Socket", []), TArrow (t_int, TArrow (TCon ("WsFrame", []), t_bool)))));
    (* ws_abort(box, code, reason): close the WsSocket whose handle box is
       [box] at once (runtime/march_http.c march_ws_abort). *)
    ("ws_abort", Mono (TArrow (TCon ("Socket", []), TArrow (t_int, TArrow (t_string, t_bool)))));
    ("ws_select", Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, TCon ("SelectResult", []))))));
    (* Dir I/O builtins — same FileError-vs-poly1 gap as the File builtins
       above (see eval.ml's dir_list/dir_mkdir/dir_mkdir_p/dir_rmdir/dir_rm_rf). *)
    ("dir_exists",      Mono (TArrow (t_string, t_bool)));
    ("dir_list",        Mono (TArrow (t_string, t_result (t_list t_string) (TCon ("FileError", [])))));
    ("dir_mkdir",       Mono (TArrow (t_string, t_result t_unit (TCon ("FileError", [])))));
    ("dir_mkdir_p",     Mono (TArrow (t_string, t_result t_unit (TCon ("FileError", [])))));
    ("dir_rmdir",       Mono (TArrow (t_string, t_result t_unit (TCon ("FileError", [])))));
    ("dir_rm_rf",       Mono (TArrow (t_string, t_result t_unit (TCon ("FileError", [])))));
    (* String extra builtins *)
    ("string_last_index_of", Mono (TArrow (t_string, TArrow (t_string, t_option t_int))));
    (* App/Supervisor builtins *)
    ("worker",          poly1 (fun a -> TArrow (a, TCon ("ChildSpec", []))));
    ("Supervisor.spec", Mono (TArrow (t_atom, TArrow (t_list (TCon ("ChildSpec", [])),
                                                       TCon ("SupervisorSpec", [])))));
    (* Dynamic supervisor builtins *)
    ("dynamic_supervisor", Mono (TArrow (t_atom, TArrow (t_atom, TCon ("ChildSpec", [])))));
    ("Supervisor.start_child",
     poly1 (fun a -> TArrow (t_atom, TArrow (TCon ("ChildSpec", []),
                                             t_result (TCon ("Pid", [a])) t_string))));
    ("Supervisor.stop_child",
     Mono (TArrow (t_atom, TArrow (t_int, t_result t_unit t_string))));
    ("Supervisor.which_children",
     Mono (TArrow (t_atom, t_list t_unit)));   (* simplified; full type is List({pid,...}) *)
    ("Supervisor.count_children",
     Mono (TArrow (t_atom, TCon ("SupervisorSpec", []))));  (* simplified return type *)
    ("App.stop",        Mono (TArrow (t_unit, t_unit)));
    (* Session-typed channel builtins — Chan.send/recv/close are special-cased in
       infer_expr for proper session type advancement. These entries just put the
       names in scope; the real typing is done in the Chan.* EApp branches. *)
    ("Chan.new",    poly2 (fun a b -> TArrow (t_string, TTuple [a; b])));
    ("Chan.send",   poly2 (fun a b -> TArrow (a, TArrow (t_unit, b))));
    ("Chan.recv",   poly1 (fun a -> TArrow (t_unit, a)));
    ("Chan.close",  Mono (TArrow (t_unit, t_unit)));
    ("Chan.choose", poly2 (fun a b -> TArrow (a, TArrow (t_atom, b))));
    ("Chan.offer",  poly1 (fun a -> TArrow (a, TTuple [t_atom; a])));
    (* Byte builtins *)
    ("byte_to_char", Mono (TArrow (t_int, t_string)));
    (* Actor message-passing builtins *)
    (* The target is a real pid: an Int would be dereferenced as one by the
       compiled runtime (specs/progress/2026-12-16-actor-cast-accepts-non-pid.md).
       A pid kept as an Int goes back through `pid_of_int`, which resolves an
       unknown index to a dead sentinel. *)
    ("actor_cast",  poly2 (fun a b -> TArrow (TCon ("Pid", [a]), TArrow (b, t_unit))));
    (* actor_call takes a call constructor's Request(m, a) and answers a; the
       request's actor is checked against the pid at the call site
       (check_call_site).  Its error is stdlib/actor.march's `CallFailure`,
       spelled bare like `FileError` below (the bare name is the type's
       canonical identity), built by the runtime (CALLERR_* tags). *)
    ("actor_call",
      let pid_a = fresh_var 0 in
      let msg_m = fresh_var 0 in
      let ret_c = fresh_var 0 in
      Poly ([get_id pid_a; get_id msg_m; get_id ret_c], [],
        TArrow (pid_a, TArrow (TCon ("Actor.Request", [msg_m; ret_c]),
                               TArrow (t_int, t_result ret_c (TCon ("CallFailure", [])))))));
    (* The typed call (specs/2026-12-15-typed-actor-call-design.md): a call
       constructor's request, answered through the handler's Reply(a). *)
    ("actor_reply", poly1 (fun a -> TArrow (TCon ("Actor.Reply", [a]), TArrow (a, t_unit))));
    (* The untyped call form: what actor_call / actor_reply were before the
       typed form (specs/2026-12-15-typed-actor-call-design.md, Compatibility). *)
    ("actor_call_untyped",
      let pid_a = fresh_var 0 in
      let msg_b = fresh_var 0 in
      let ret_c = fresh_var 0 in
      Poly ([get_id pid_a; get_id msg_b; get_id ret_c], [],
        TArrow (pid_a, TArrow (msg_b, TArrow (t_int, t_result ret_c t_string)))));
    ("actor_reply_untyped", poly2 (fun a b -> TArrow (a, TArrow (b, t_unit))));
    (* Decline a call with a reason: the caller gets Err(Abandoned(reason)). *)
    ("actor_abandon", poly1 (fun a -> TArrow (TCon ("Actor.Reply", [a]), TArrow (t_string, t_unit))));
    (* Hold a call's reply ref across handler turns (see march_actor_reply_retain). *)
    ("actor_reply_retain", poly1 (fun a -> TArrow (a, a)));
    (* actor_send_after/actor_cancel_timer (specs/progress/2026-08-12-language-
       level-timers.md): schedule msg for delivery to pid after delay_ms
       milliseconds, returning an opaque TimerRef; actor_cancel_timer(ref)
       cancels a still-pending one. Named with the "actor_" raw-builtin
       prefix (like actor_cast/actor_call/actor_reply, all wrapped by clean
       Actor.* names in stdlib/actor.march) rather than left bare like
       self/spawn/send: a bare `send_after`/`cancel_timer` March-level
       wrapper of the SAME name recursing into itself instead of reaching
       the builtin is exactly the documented System.mem_peak_bytes/
       peak_rss_bytes pitfall (stdlib/system.march) — March has no way to
       call a shadowed global from inside a same-named local fn. `a` (the
       pid slot) is left unconstrained: self() returns Int and a real
       spawn() Pid(a) is a distinct heap type, and both reach it. TimerRef carries no type parameter (not CancelToken(a)-
       shaped): a timer is not associated with any particular actor's state
       type. *)
    ("actor_send_after", poly2 (fun a b ->
        TArrow (a, TArrow (b, TArrow (t_int, TCon ("TimerRef", []))))));
    ("actor_cancel_timer", Mono (TArrow (TCon ("TimerRef", []), t_unit)));
    (* Logger builtins — 0-arg variants typed as Mono(result) so foo() works *)
    ("logger_set_level",   Mono (TArrow (t_int, t_unit)));
    ("logger_get_level",   Mono t_int);
    ("logger_add_context", Mono (TArrow (t_string, TArrow (t_string, t_unit))));
    ("logger_clear_context", Mono t_unit);
    ("logger_get_context", Mono (t_list (TTuple [t_string; t_string])));
    ("logger_write",       Mono (TArrow (t_string, TArrow (t_string,
        TArrow (t_list (TTuple [t_string; t_string]),
        TArrow (t_list (TTuple [t_string; t_string]), t_unit))))));
    (* Logger v2: structured field stack.  LogValue and LogField are
       declared in stdlib/logger.march; the builtins are typed
       polymorphic on those constructors and the typechecker
       reconciles them at the call site. *)
    ("logger_add_field",     poly1 (fun a -> TArrow (t_string, TArrow (a, t_unit))));
    ("logger_field_count",   Mono t_int);
    ("logger_pop_to_depth",  Mono (TArrow (t_int, t_unit)));
    ("logger_get_fields",    poly1 (fun a -> a));
    (* Logger v2 appender pipeline.  Polymorphic so the LogEntry /
       Appender constructor types declared in stdlib/logger.march
       unify at the call site. *)
    ("logger_register_appender",
       poly1 (fun a -> TArrow (t_string, TArrow (a, t_unit))));
    ("logger_remove_appender",   Mono (TArrow (t_string, t_unit)));
    (* Diagnostics crash observers (stdlib/diagnostics.march).  Polymorphic
       like the appender pipeline above: Diagnostics.DiagCrash and the
       context's DiagnosticValue are stdlib types the call sites fix. *)
    ("diag_observe",     poly1 (fun a -> TArrow (TArrow (a, t_unit), t_int)));
    ("diag_unobserve",   Mono (TArrow (t_int, t_unit)));
    ("diag_context_get", poly1 (fun a -> a));
    ("diag_context_set", poly1 (fun a -> TArrow (a, t_unit)));
    ("logger_clear_appenders",   Mono t_unit);
    ("logger_appender_names",    Mono (t_list t_string));
    ("logger_dispatch",
       poly1 (fun a -> TArrow (t_string, TArrow (t_string,
              TArrow (t_string, TArrow (a, t_unit))))));
    ("logger_set_module_level",
       Mono (TArrow (t_string, TArrow (t_int, t_unit))));
    ("logger_clear_module_level", Mono (TArrow (t_string, t_unit)));
    ("logger_module_level",       Mono (TArrow (t_string, t_int)));
    (* Process builtins — 0-arg variants typed as Mono(result) *)
    ("process_env",        Mono (TArrow (t_string, t_option t_string)));
    ("process_set_env",    Mono (TArrow (t_string, TArrow (t_string, t_unit))));
    ("process_cwd",        Mono t_string);
    ("process_exit",       Mono (TArrow (t_int, t_unit)));
    ("process_argv",       Mono (t_list t_string));
    ("process_pid",        Mono t_int);
    (* process_spawn_sync/lines/async always fail with a String reason (see
       eval.ml and runtime/march_runtime.c) — the error type is Mono, not a
       polymorphic `e`.  process_spawn_lines returns the RAW stdout String on
       both backends; Process.run_stream splits it into a Seq(String). *)
    ("process_spawn_sync", Mono
        (TArrow (t_string, TArrow (t_list t_string,
          t_result (TCon ("ProcessResult", [])) t_string))));
    ("process_spawn_lines", Mono
        (TArrow (t_string, TArrow (t_list t_string,
          t_result t_string t_string))));
    (* The child inherits stdin, stdout and stderr.  The ProcessResult holds
       its exit code and two empty strings; Process.run_inherit gives the code. *)
    ("process_spawn_inherit", Mono
        (TArrow (t_string, TArrow (t_list t_string,
          t_result (TCon ("ProcessResult", [])) t_string))));
    (* Async (non-blocking) process spawn *)
    ("process_spawn_async", Mono
        (TArrow (t_string, TArrow (t_list t_string,
          t_result (TCon ("LiveProcess", [])) t_string))));
    ("process_read_line", Mono
        (TArrow (TCon ("LiveProcess", []), t_option t_string)));
    ("process_write", Mono
        (TArrow (TCon ("LiveProcess", []), TArrow (t_string, t_unit))));
    ("process_kill_proc", Mono
        (TArrow (TCon ("LiveProcess", []), t_unit)));
    ("process_wait_proc", Mono
        (TArrow (TCon ("LiveProcess", []), t_int)));
    (* Actor self/receive builtins — 0-arg: foo() parses as EApp(f,[])
       so infer_app returns the type directly without unwrapping TArrow *)
    ("self",    Mono t_int);
    ("receive", poly1 (fun a -> a));
    (* Crypto / encoding builtins *)
    (* sha256(data: Bytes): String -- a 64-char lowercase HEX string, like
       md5/sha512/Crypto.sha256, and like what BOTH implementations have always
       returned (eval_builtins' arm via Digestif.to_hex, march_sha256 via
       march_string_lit). Until 2026-09-24 this said Bytes -> Bytes, so
       `Bytes.length(sha256(b))` typechecked and then read a march_string as a
       Bytes ctor: a match failure interpreted, SIGBUS compiled. For a raw
       digest use hmac_sha256_bytes / sha1_bytes, which really return Bytes. *)
    ("sha256",          Mono (TArrow (TCon ("Bytes", []), t_string)));
    (* hmac_sha256(key, msg): String-domain HMAC. Canonical signature matches
       the native runtime (march_hmac_sha256 reads march_string args) and the
       eval builtin — both return Result(Bytes, String). *)
    ("hmac_sha256",     Mono (TArrow (t_string, TArrow (t_string,
        TCon ("Result", [TCon ("Bytes", []); t_string])))));
    (* hmac_sha256_bytes(key, msg): Bytes-domain HMAC, bare Bytes result *)
    ("hmac_sha256_bytes", Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TCon ("Bytes", [])))));
    (* ed25519 / X25519 (runtime/march_nacl.c). A wrong-length argument gives
       EMPTY Bytes (verify: false), never an abort; stdlib/node_cert.march
       checks. seed_keypair: 32-byte seed -> 64-byte sk (seed || pk). *)
    ("ed25519_seed_keypair", Mono (TArrow (TCon ("Bytes", []), TCon ("Bytes", []))));
    ("ed25519_sign",    Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TCon ("Bytes", [])))));
    ("ed25519_verify",  Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TArrow (TCon ("Bytes", []), t_bool)))));
    ("x25519",          Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TCon ("Bytes", [])))));
    (* ML-KEM-768 / ML-DSA-65 (runtime/march_pqc.c). Randomness is an
       argument; a wrong-length argument or rejected key gives EMPTY Bytes
       (verify: false). stdlib/ml_kem.march and ml_dsa.march check. *)
    ("mlkem768_keypair", Mono (TArrow (TCon ("Bytes", []), TCon ("Bytes", []))));
    ("mlkem768_encaps",  Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TCon ("Bytes", [])))));
    ("mlkem768_decaps",  Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TCon ("Bytes", [])))));
    ("mldsa65_keypair",  Mono (TArrow (TCon ("Bytes", []), TCon ("Bytes", []))));
    ("mldsa65_sign",     Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TArrow (TCon ("Bytes", []), TCon ("Bytes", []))))));
    ("mldsa65_verify",   Mono (TArrow (TCon ("Bytes", []), TArrow (TCon ("Bytes", []),
        TArrow (TCon ("Bytes", []), t_bool)))));
    ("pbkdf2_sha256",   Mono (TArrow (t_string, TArrow (TCon ("Bytes", []),
        TArrow (t_int, TArrow (t_int,
        TCon ("Result", [TCon ("Bytes", []); t_string])))))));
    ("base64_encode",   Mono (TArrow (TCon ("Bytes", []), t_string)));
    ("base64_decode",   Mono (TArrow (t_string,
        TCon ("Result", [TCon ("Bytes", []); t_string]))));
    ("random_bytes",    Mono (TArrow (t_int, TCon ("Bytes", []))));
    (* random_int(lo, hi): uniform in [lo, hi] from the OS generator, no
       allocation.  Backs Random.int. *)
    ("random_int",      Mono (TArrow (t_int, TArrow (t_int, t_int))));
    (* Bytes <-> NativeU8Arr bridge: pure data movement, not a capability. *)
    ("bytes_to_u8_arr", Mono (TArrow (TCon ("Bytes", []), TCon ("NativeU8Arr", []))));
    ("u8_arr_to_bytes", Mono (TArrow (TCon ("NativeU8Arr", []), TCon ("Bytes", []))));
    ("bytes_from_list", Mono (TArrow (t_list t_int, TCon ("Bytes", []))));
    (* stdlib_* variants — used by module wrappers that shadow the base names.
       stdlib_base64_encode accepts String only at the type-checker level;
       callers should convert Bytes to String with bytes_to_string first. *)
    ("stdlib_sha256",         Mono (TArrow (t_string, t_string)));
    ("stdlib_sha512",         Mono (TArrow (t_string, t_string)));
    (* sha1_bytes takes Bytes: its one caller (UUID.v5) hashes a raw 16-byte
       namespace, and march_sha1_bytes reads the Bytes payload. *)
    ("sha1_bytes",            Mono (TArrow (TCon ("Bytes", []), TCon ("Bytes", []))));
    ("stdlib_random_bytes",   Mono (TArrow (t_int, TCon ("Bytes", []))));
    ("stdlib_base64_encode",  Mono (TArrow (t_string, t_string)));
    ("stdlib_base64_decode",  Mono (TArrow (t_string,
        TCon ("Result", [TCon ("Bytes", []); t_string]))));
    ("stdlib_hmac_sha256",    Mono (TArrow (t_string, TArrow (t_string,
        TCon ("Result", [TCon ("Bytes", []); t_string])))));
    (* Compress builtins — gzip, deflate, zstd, brotli C-level shims.
       Called directly by stdlib/compress.march and any code that needs
       compression without `import Compress` (not in stdlib_file_list). *)
    ("stdlib_gzip_encode",    Mono (TArrow (TCon ("Bytes", []), TArrow (t_int,
        TCon ("Result", [TCon ("Bytes", []); t_string])))));
    ("stdlib_gzip_decode",    Mono (TArrow (TCon ("Bytes", []),
        TCon ("Result", [TCon ("Bytes", []); t_string]))));
    ("stdlib_deflate_encode", Mono (TArrow (TCon ("Bytes", []),
        TCon ("Result", [TCon ("Bytes", []); t_string]))));
    ("stdlib_deflate_decode", Mono (TArrow (TCon ("Bytes", []),
        TCon ("Result", [TCon ("Bytes", []); t_string]))));
    ("stdlib_zstd_encode",    Mono (TArrow (TCon ("Bytes", []), TArrow (t_int,
        TCon ("Result", [TCon ("Bytes", []); t_string])))));
    ("stdlib_zstd_decode",    Mono (TArrow (TCon ("Bytes", []),
        TCon ("Result", [TCon ("Bytes", []); t_string]))));
    ("stdlib_brotli_encode",  Mono (TArrow (TCon ("Bytes", []), TArrow (t_int, TArrow (t_int,
        TCon ("Result", [TCon ("Bytes", []); t_string]))))));
    ("stdlib_brotli_decode",  Mono (TArrow (TCon ("Bytes", []),
        TCon ("Result", [TCon ("Bytes", []); t_string]))));
    (* NativeArray builtins — flat OCaml arrays for fast numeric loops (P10).
       NativeIntArr / NativeFloatArr are opaque types (0-arity constructors).
       These builtins are interpreter-path only; compiled mode support is
       tracked in specs/optimizations.md P10 Phase 2. *)
    (* Int array *)
    ("native_int_arr_make",
       Mono (TArrow (t_int, TArrow (t_int, TCon ("NativeIntArr", [])))));
    ("native_int_arr_length",
       Mono (TArrow (TCon ("NativeIntArr", []), t_int)));
    ("native_int_arr_get",
       Mono (TArrow (TCon ("NativeIntArr", []), TArrow (t_int, t_int))));
    ("native_int_arr_set",
       Mono (TArrow (TCon ("NativeIntArr", []),
             TArrow (t_int, TArrow (t_int, TCon ("NativeIntArr", []))))));
    ("native_int_arr_sum",
       Mono (TArrow (TCon ("NativeIntArr", []), t_int)));
    ("native_int_arr_sort",
       Mono (TArrow (TCon ("NativeIntArr", []), TCon ("NativeIntArr", []))));
    ("native_int_arr_min",
       Mono (TArrow (TCon ("NativeIntArr", []), t_int)));
    ("native_int_arr_max",
       Mono (TArrow (TCon ("NativeIntArr", []), t_int)));
    ("native_int_arr_sumsq_dev",
       Mono (TArrow (TCon ("NativeIntArr", []), TArrow (t_float, t_float))));
    ("native_int_arr_map",
       Mono (TArrow (TCon ("NativeIntArr", []),
             TArrow (TArrow (t_int, t_int), TCon ("NativeIntArr", [])))));
    ("native_int_arr_map2",
       Mono (TArrow (TCon ("NativeIntArr", []),
             TArrow (TCon ("NativeIntArr", []),
             TArrow (TArrow (t_int, TArrow (t_int, t_int)), TCon ("NativeIntArr", []))))));
    ("native_int_arr_to_float_arr",
       Mono (TArrow (TCon ("NativeIntArr", []), TCon ("NativeFloatArr", []))));
    ("native_int_arr_fold",
       poly1 (fun a ->
         TArrow (a, TArrow (TCon ("NativeIntArr", []),
                   TArrow (TArrow (a, TArrow (t_int, a)), a)))));
    ("native_int_arr_from_list",
       Mono (TArrow (t_list t_int, TCon ("NativeIntArr", []))));
    ("native_int_arr_to_list",
       Mono (TArrow (TCon ("NativeIntArr", []), t_list t_int)));
    (* Float array *)
    ("native_float_arr_make",
       Mono (TArrow (t_int, TArrow (t_float, TCon ("NativeFloatArr", [])))));
    ("native_float_arr_length",
       Mono (TArrow (TCon ("NativeFloatArr", []), t_int)));
    ("native_float_arr_get",
       Mono (TArrow (TCon ("NativeFloatArr", []), TArrow (t_int, t_float))));
    ("native_float_arr_set",
       Mono (TArrow (TCon ("NativeFloatArr", []),
             TArrow (t_int, TArrow (t_float, TCon ("NativeFloatArr", []))))));
    ("native_float_arr_sum",
       Mono (TArrow (TCon ("NativeFloatArr", []), t_float)));
    ("native_float_arr_sort",
       Mono (TArrow (TCon ("NativeFloatArr", []), TCon ("NativeFloatArr", []))));
    ("native_float_arr_min",
       Mono (TArrow (TCon ("NativeFloatArr", []), t_float)));
    ("native_float_arr_max",
       Mono (TArrow (TCon ("NativeFloatArr", []), t_float)));
    ("native_float_arr_sumsq_dev",
       Mono (TArrow (TCon ("NativeFloatArr", []), TArrow (t_float, t_float))));
    ("native_float_arr_map",
       Mono (TArrow (TCon ("NativeFloatArr", []),
             TArrow (TArrow (t_float, t_float), TCon ("NativeFloatArr", [])))));
    ("native_float_arr_map2",
       Mono (TArrow (TCon ("NativeFloatArr", []),
             TArrow (TCon ("NativeFloatArr", []),
             TArrow (TArrow (t_float, TArrow (t_float, t_float)), TCon ("NativeFloatArr", []))))));
    ("native_float_arr_fold",
       poly1 (fun a ->
         TArrow (a, TArrow (TCon ("NativeFloatArr", []),
                   TArrow (TArrow (a, TArrow (t_float, a)), a)))));
    ("native_float_arr_from_list",
       Mono (TArrow (t_list t_float, TCon ("NativeFloatArr", []))));
    ("native_float_arr_to_list",
       Mono (TArrow (TCon ("NativeFloatArr", []), t_list t_float)));
    ("native_int_arr_filter_mask",
       Mono (TArrow (TCon ("NativeIntArr", []),
             TArrow (TCon ("TypedArray", [t_bool]), TCon ("NativeIntArr", [])))));
    ("native_float_arr_filter_mask",
       Mono (TArrow (TCon ("NativeFloatArr", []),
             TArrow (TCon ("TypedArray", [t_bool]), TCon ("NativeFloatArr", [])))));
    (* Narrow-width NativeArray families — f32/i32/u8 (P10 narrow types).
       Opaque 0-arity types, same shape as NativeIntArr/NativeFloatArr above.
       No min / max / sumsq_dev / filter_mask for these widths -- only the
       9-op family + fold + conversions. *)
    (* f32 *)
    ("native_f32_arr_make",
       Mono (TArrow (t_int, TArrow (t_float, TCon ("NativeF32Arr", [])))));
    ("native_f32_arr_length",
       Mono (TArrow (TCon ("NativeF32Arr", []), t_int)));
    ("native_f32_arr_get",
       Mono (TArrow (TCon ("NativeF32Arr", []), TArrow (t_int, t_float))));
    ("native_f32_arr_set",
       Mono (TArrow (TCon ("NativeF32Arr", []),
             TArrow (t_int, TArrow (t_float, TCon ("NativeF32Arr", []))))));
    ("native_f32_arr_sum",
       Mono (TArrow (TCon ("NativeF32Arr", []), t_float)));
    ("native_f32_arr_sort",
       Mono (TArrow (TCon ("NativeF32Arr", []), TCon ("NativeF32Arr", []))));
    ("native_f32_arr_map",
       Mono (TArrow (TCon ("NativeF32Arr", []),
             TArrow (TArrow (t_float, t_float), TCon ("NativeF32Arr", [])))));
    ("native_f32_arr_map2",
       Mono (TArrow (TCon ("NativeF32Arr", []),
             TArrow (TCon ("NativeF32Arr", []),
             TArrow (TArrow (t_float, TArrow (t_float, t_float)), TCon ("NativeF32Arr", []))))));
    ("native_f32_arr_fold",
       poly1 (fun a ->
         TArrow (a, TArrow (TCon ("NativeF32Arr", []),
                   TArrow (TArrow (a, TArrow (t_float, a)), a)))));
    ("native_f32_arr_from_list",
       Mono (TArrow (t_list t_float, TCon ("NativeF32Arr", []))));
    ("native_f32_arr_to_list",
       Mono (TArrow (TCon ("NativeF32Arr", []), t_list t_float)));
    (* i32 *)
    ("native_i32_arr_make",
       Mono (TArrow (t_int, TArrow (t_int, TCon ("NativeI32Arr", [])))));
    ("native_i32_arr_length",
       Mono (TArrow (TCon ("NativeI32Arr", []), t_int)));
    ("native_i32_arr_get",
       Mono (TArrow (TCon ("NativeI32Arr", []), TArrow (t_int, t_int))));
    ("native_i32_arr_set",
       Mono (TArrow (TCon ("NativeI32Arr", []),
             TArrow (t_int, TArrow (t_int, TCon ("NativeI32Arr", []))))));
    ("native_i32_arr_sum",
       Mono (TArrow (TCon ("NativeI32Arr", []), t_int)));
    ("native_i32_arr_sort",
       Mono (TArrow (TCon ("NativeI32Arr", []), TCon ("NativeI32Arr", []))));
    ("native_i32_arr_map",
       Mono (TArrow (TCon ("NativeI32Arr", []),
             TArrow (TArrow (t_int, t_int), TCon ("NativeI32Arr", [])))));
    ("native_i32_arr_map2",
       Mono (TArrow (TCon ("NativeI32Arr", []),
             TArrow (TCon ("NativeI32Arr", []),
             TArrow (TArrow (t_int, TArrow (t_int, t_int)), TCon ("NativeI32Arr", []))))));
    ("native_i32_arr_fold",
       poly1 (fun a ->
         TArrow (a, TArrow (TCon ("NativeI32Arr", []),
                   TArrow (TArrow (a, TArrow (t_int, a)), a)))));
    ("native_i32_arr_from_list",
       Mono (TArrow (t_list t_int, TCon ("NativeI32Arr", []))));
    ("native_i32_arr_to_list",
       Mono (TArrow (TCon ("NativeI32Arr", []), t_list t_int)));
    (* u8 *)
    ("native_u8_arr_make",
       Mono (TArrow (t_int, TArrow (t_int, TCon ("NativeU8Arr", [])))));
    ("native_u8_arr_length",
       Mono (TArrow (TCon ("NativeU8Arr", []), t_int)));
    ("native_u8_arr_get",
       Mono (TArrow (TCon ("NativeU8Arr", []), TArrow (t_int, t_int))));
    ("native_u8_arr_set",
       Mono (TArrow (TCon ("NativeU8Arr", []),
             TArrow (t_int, TArrow (t_int, TCon ("NativeU8Arr", []))))));
    ("native_u8_arr_sum",
       Mono (TArrow (TCon ("NativeU8Arr", []), t_int)));
    ("native_u8_arr_sort",
       Mono (TArrow (TCon ("NativeU8Arr", []), TCon ("NativeU8Arr", []))));
    ("native_u8_arr_map",
       Mono (TArrow (TCon ("NativeU8Arr", []),
             TArrow (TArrow (t_int, t_int), TCon ("NativeU8Arr", [])))));
    ("native_u8_arr_map2",
       Mono (TArrow (TCon ("NativeU8Arr", []),
             TArrow (TCon ("NativeU8Arr", []),
             TArrow (TArrow (t_int, TArrow (t_int, t_int)), TCon ("NativeU8Arr", []))))));
    ("native_u8_arr_fold",
       poly1 (fun a ->
         TArrow (a, TArrow (TCon ("NativeU8Arr", []),
                   TArrow (TArrow (a, TArrow (t_int, a)), a)))));
    ("native_u8_arr_from_list",
       Mono (TArrow (t_list t_int, TCon ("NativeU8Arr", []))));
    ("native_u8_arr_to_list",
       Mono (TArrow (TCon ("NativeU8Arr", []), t_list t_int)));
    (* Conversions *)
    ("native_float_to_f32_arr",
       Mono (TArrow (TCon ("NativeFloatArr", []), TCon ("NativeF32Arr", []))));
    ("native_f32_to_float_arr",
       Mono (TArrow (TCon ("NativeF32Arr", []), TCon ("NativeFloatArr", []))));
    ("native_int_to_i32_arr",
       Mono (TArrow (TCon ("NativeIntArr", []), TCon ("NativeI32Arr", []))));
    ("native_i32_to_int_arr",
       Mono (TArrow (TCon ("NativeI32Arr", []), TCon ("NativeIntArr", []))));
    ("native_int_to_u8_arr",
       Mono (TArrow (TCon ("NativeIntArr", []), TCon ("NativeU8Arr", []))));
    ("native_u8_to_int_arr",
       Mono (TArrow (TCon ("NativeU8Arr", []), TCon ("NativeIntArr", []))));
    ("native_i32_to_f32_arr",
       Mono (TArrow (TCon ("NativeI32Arr", []), TCon ("NativeF32Arr", []))));
    ("native_u8_to_f32_arr",
       Mono (TArrow (TCon ("NativeU8Arr", []), TCon ("NativeF32Arr", []))));
    (* TypedArray builtins — contiguous native arrays for columnar DataFrame storage *)
    ("typed_array_create",   poly1 (fun a ->
        TArrow (t_int, TArrow (a, TCon ("TypedArray", [a])))));
    ("typed_array_get",      poly1 (fun a ->
        TArrow (TCon ("TypedArray", [a]), TArrow (t_int, a))));
    ("typed_array_set",      poly1 (fun a ->
        TArrow (TCon ("TypedArray", [a]), TArrow (t_int, TArrow (a, TCon ("TypedArray", [a]))))));
    ("typed_array_length",   poly1 (fun a ->
        TArrow (TCon ("TypedArray", [a]), t_int)));
    ("typed_array_slice",    poly1 (fun a ->
        TArrow (TCon ("TypedArray", [a]), TArrow (t_int, TArrow (t_int, TCon ("TypedArray", [a]))))));
    ("typed_array_map",      poly2 (fun a b ->
        TArrow (TCon ("TypedArray", [a]), TArrow (TArrow (a, b), TCon ("TypedArray", [b])))));
    ("typed_array_filter",   poly1 (fun a ->
        TArrow (TCon ("TypedArray", [a]), TArrow (TCon ("TypedArray", [t_bool]), TCon ("TypedArray", [a])))));
    ("typed_array_fold",     poly2 (fun a b ->
        TArrow (TCon ("TypedArray", [a]), TArrow (b, TArrow (TArrow (b, TArrow (a, b)), b)))));
    ("typed_array_from_list", poly1 (fun a ->
        TArrow (t_list a, TCon ("TypedArray", [a]))));
    ("typed_array_to_list",  poly1 (fun a ->
        TArrow (TCon ("TypedArray", [a]), t_list a)));
    (* RingBuf builtins — fixed-capacity circular buffer, always_linear
       (typecheck_env.ml seeds the name). Every operation CONSUMES the buffer:
       a mutator returns it, a reader returns its answer beside it, a
       terminator (to_list, drop) ends it. Elements stay unrestricted; a
       buffer silently overwrites its oldest element, so it cannot hold a
       value that must be consumed, and these generics deliberately do not
       opt in to linear elements. Part C, Phase C2. *)
    ("ring_buf_make",        poly1 (fun a ->
        TArrow (t_int, TCon ("RingBuf", [a]))));
    ("ring_buf_push",        poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TArrow (a, TCon ("RingBuf", [a])))));
    ("ring_buf_pop",         poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TTuple [t_option a; TCon ("RingBuf", [a])])));
    ("ring_buf_get",         poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TArrow (t_int, TTuple [t_option a; TCon ("RingBuf", [a])]))));
    ("ring_buf_peek_oldest", poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TTuple [t_option a; TCon ("RingBuf", [a])])));
    ("ring_buf_peek_newest", poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TTuple [t_option a; TCon ("RingBuf", [a])])));
    ("ring_buf_size",        poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TTuple [t_int; TCon ("RingBuf", [a])])));
    ("ring_buf_cap",         poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TTuple [t_int; TCon ("RingBuf", [a])])));
    ("ring_buf_clear",       poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TCon ("RingBuf", [a]))));
    ("ring_buf_snapshot",    poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), TTuple [t_list a; TCon ("RingBuf", [a])])));
    ("ring_buf_to_list",     poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), t_list a)));
    ("ring_buf_drop",        poly1 (fun a ->
        TArrow (TCon ("RingBuf", [a]), t_unit)));
    (* TLS builtins — tls_client_ctx, tls_server_ctx, etc.  All fail with a
       String reason (see runtime/march_tls.c's make_err) — Mono, not a
       polymorphic `e`. *)
    ("tls_client_ctx",       Mono
        (TArrow (t_string, TArrow (t_list t_string, TArrow (t_int, TArrow (t_int,
          t_result t_int t_string))))));
    ("tls_server_ctx",       Mono
        (TArrow (t_string, TArrow (t_string, TArrow (t_string, TArrow (t_list t_string,
          TArrow (t_int, t_result t_int t_string)))))));
    ("tls_connect",          Mono
        (TArrow (t_int, TArrow (t_int, TArrow (t_string, t_result t_int t_string)))));
    ("tls_accept",           Mono
        (TArrow (t_int, TArrow (t_int, t_result t_int t_string))));
    ("tls_read",             Mono
        (TArrow (t_int, TArrow (t_int, t_result t_string t_string))));
    ("tls_read_timeout",     Mono
        (TArrow (t_int, TArrow (t_int, TArrow (t_int, t_result (t_option t_string) t_string)))));
    ("tls_write",            Mono
        (TArrow (t_int, TArrow (t_string, t_result t_int t_string))));
    ("tls_close",            Mono (TArrow (t_int, t_unit)));
    ("tls_ctx_free",         Mono (TArrow (t_int, t_unit)));
    ("tls_negotiated_alpn",  Mono (TArrow (t_int, t_option t_string)));
    ("tls_peer_cn",          Mono (TArrow (t_int, t_option t_string)));
    (* Key-exchange groups (runtime/march_tls.c): replace a context's list,
       read the agreed group, and ask whether the linked OpenSSL has the
       hybrid post-quantum X25519MLKEM768 that new contexts offer first. *)
    ("tls_ctx_set_groups",   Mono (TArrow (t_int, TArrow (t_string, t_result t_int t_string))));
    ("tls_negotiated_group", Mono (TArrow (t_int, t_option t_string)));
    ("tls_pq_available",     Mono (TArrow (t_unit, t_bool)));
    (* HTML template builtins — generated by ~H sigil desugar *)
    (* html_auto_escape: ∀a. a -> String
       Accepts any value: Html.Safe, IOList, String, or other (escaped).
       The desugar emits html_auto_escape(x) for each ${x} in ~H sigils. *)
    ("html_auto_escape",   poly1 (fun a -> TArrow (a, t_string)));
    (* html_escape_ctx: ∀a. Int -> a -> String
       The escaper id is chosen at COMPILE time from the parse context
       (lib/ctxesc/automaton.ml) and arrives as a literal. The value stays
       polymorphic so the desugarer need not know the hole's type, but
       llvm_emit normalises it to a String before the call — the runtime must
       never dispatch on a heap tag. See the "Carried over from Task 0" note in
       specs/plans/2026-08-05-contextual-autoescaping.md. *)
    ("html_escape_ctx",    poly1 (fun a -> TArrow (t_int, TArrow (a, t_string))));
    (* html_hole: ∀a. Int -> a -> IOList
       What the ~H desugar emits for each hole.  Same escaper id and same
       escaping as html_escape_ctx, but the result is an IOList, so a nested
       IOList partial in HTML context is linked into the template as is
       instead of being flattened into a String. *)
    ("html_hole",          poly1 (fun a -> TArrow (t_int, TArrow (a, TCon ("IOList", [])))));
    (* iolist_hash_fnv1a: IOList -> String
       FNV-1a 64-bit hash over segments, returns 16-char hex string.
       Used by IOList.hash and Html.content_hash for ETag generation. *)
    ("iolist_hash_fnv1a",  Mono (TArrow (TCon ("IOList", []), t_string)));
    (* Distributed OTP L4 — function-by-identity remote registry.
       remote_ref_hashes(module, fn) returns (sig_hash, impl_hash) from the CAS
       pipeline (compiled path) or deterministic FNV-1a hashes (eval path).
       remote_register_stub(impl_hash, sig_hash, stub) enrolls a marshalling stub
       in the C-level registry; stub type is unconstrained (poly) so the caller
       can pass any function value. Returns 0 on success, -1 on failure.
       remote_count() returns the number of enrolled remote targets (testing). *)
    ("remote_ref_hashes",    Mono (TArrow (t_string, TArrow (t_string, TTuple [t_string; t_string]))));
    ("remote_register_stub", poly1 (fun a -> TArrow (t_string, TArrow (t_string, TArrow (a, t_int)))));
    ("remote_count",         Mono t_int);
    (* Compiler-emitted enroll/stub dispatch builtins (L4).
       remote_check(impl_hash, sig_hash): 0=not enrolled, 1=sig match, 2=TypeMismatch.
       remote_invoke(impl_hash, args): calls the enrolled stub or None if not found. *)
    ("remote_check",  Mono (TArrow (t_string, TArrow (t_string, t_int))));
    ("remote_invoke", Mono (TArrow (t_string, TArrow (TCon ("List", [t_int]),
                        TCon ("Option", [TCon ("Result", [TCon ("List", [t_int]); t_string])])))));
    (* Simd -- explicit 128-bit SIMD vector types (F32x4/F64x2/I32x4/I64x2/U8x16).
       127 builtins per the op grid in
       docs/superpowers/plans/2026-08-10-simd-vector-types.md (Global Constraints).
       Interpreter-path only here; compiled (LLVM) support is a later task.
       simd_<t>_<op> naming; stdlib Simd module wraps as <op>_<t> with refinement-typed
       lane indices. *)
    (* f32x4 *)
    ("simd_f32x4_splat", Mono (TArrow (t_float, TCon ("F32x4", []))));
    ("simd_f32x4_make", Mono (TArrow (t_float, TArrow (t_float, TArrow (t_float, TArrow (t_float, TCon ("F32x4", [])))))));
    ("simd_f32x4_extract", Mono (TArrow (TCon ("F32x4", []), TArrow (t_int, t_float))));
    ("simd_f32x4_replace", Mono (TArrow (TCon ("F32x4", []), TArrow (t_int, TArrow (t_float, TCon ("F32x4", []))))));
    ("simd_f32x4_load", Mono (TArrow (TCon ("NativeF32Arr", []), TArrow (t_int, TCon ("F32x4", [])))));
    ("simd_f32x4_store", Mono (TArrow (TCon ("NativeF32Arr", []), TArrow (t_int, TArrow (TCon ("F32x4", []), TCon ("NativeF32Arr", []))))));
    ("simd_f32x4_eq", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_lt", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_gt", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_and", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_or", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_xor", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_not", Mono (TArrow (TCon ("F32x4", []), TCon ("F32x4", []))));
    ("simd_f32x4_select", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", []))))));
    ("simd_f32x4_any", Mono (TArrow (TCon ("F32x4", []), t_bool)));
    ("simd_f32x4_all", Mono (TArrow (TCon ("F32x4", []), t_bool)));
    ("simd_f32x4_first_set", Mono (TArrow (TCon ("F32x4", []), t_int)));
    ("simd_f32x4_add", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_sub", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_mul", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_div", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_min", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_max", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", [])))));
    ("simd_f32x4_fma", Mono (TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TArrow (TCon ("F32x4", []), TCon ("F32x4", []))))));
    ("simd_f32x4_sqrt", Mono (TArrow (TCon ("F32x4", []), TCon ("F32x4", []))));
    ("simd_f32x4_sum", Mono (TArrow (TCon ("F32x4", []), t_float)));
    ("simd_f32x4_hmin", Mono (TArrow (TCon ("F32x4", []), t_float)));
    ("simd_f32x4_hmax", Mono (TArrow (TCon ("F32x4", []), t_float)));
    (* f64x2 *)
    ("simd_f64x2_splat", Mono (TArrow (t_float, TCon ("F64x2", []))));
    ("simd_f64x2_make", Mono (TArrow (t_float, TArrow (t_float, TCon ("F64x2", [])))));
    ("simd_f64x2_extract", Mono (TArrow (TCon ("F64x2", []), TArrow (t_int, t_float))));
    ("simd_f64x2_replace", Mono (TArrow (TCon ("F64x2", []), TArrow (t_int, TArrow (t_float, TCon ("F64x2", []))))));
    ("simd_f64x2_load", Mono (TArrow (TCon ("NativeFloatArr", []), TArrow (t_int, TCon ("F64x2", [])))));
    ("simd_f64x2_store", Mono (TArrow (TCon ("NativeFloatArr", []), TArrow (t_int, TArrow (TCon ("F64x2", []), TCon ("NativeFloatArr", []))))));
    ("simd_f64x2_eq", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_lt", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_gt", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_and", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_or", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_xor", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_not", Mono (TArrow (TCon ("F64x2", []), TCon ("F64x2", []))));
    ("simd_f64x2_select", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", []))))));
    ("simd_f64x2_any", Mono (TArrow (TCon ("F64x2", []), t_bool)));
    ("simd_f64x2_all", Mono (TArrow (TCon ("F64x2", []), t_bool)));
    ("simd_f64x2_first_set", Mono (TArrow (TCon ("F64x2", []), t_int)));
    ("simd_f64x2_add", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_sub", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_mul", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_div", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_min", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_max", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", [])))));
    ("simd_f64x2_fma", Mono (TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TArrow (TCon ("F64x2", []), TCon ("F64x2", []))))));
    ("simd_f64x2_sqrt", Mono (TArrow (TCon ("F64x2", []), TCon ("F64x2", []))));
    ("simd_f64x2_sum", Mono (TArrow (TCon ("F64x2", []), t_float)));
    ("simd_f64x2_hmin", Mono (TArrow (TCon ("F64x2", []), t_float)));
    ("simd_f64x2_hmax", Mono (TArrow (TCon ("F64x2", []), t_float)));
    (* i32x4 *)
    ("simd_i32x4_splat", Mono (TArrow (t_int, TCon ("I32x4", []))));
    ("simd_i32x4_make", Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TCon ("I32x4", [])))))));
    ("simd_i32x4_extract", Mono (TArrow (TCon ("I32x4", []), TArrow (t_int, t_int))));
    ("simd_i32x4_replace", Mono (TArrow (TCon ("I32x4", []), TArrow (t_int, TArrow (t_int, TCon ("I32x4", []))))));
    ("simd_i32x4_load", Mono (TArrow (TCon ("NativeI32Arr", []), TArrow (t_int, TCon ("I32x4", [])))));
    ("simd_i32x4_store", Mono (TArrow (TCon ("NativeI32Arr", []), TArrow (t_int, TArrow (TCon ("I32x4", []), TCon ("NativeI32Arr", []))))));
    ("simd_i32x4_eq", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_lt", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_gt", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_and", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_or", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_xor", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_not", Mono (TArrow (TCon ("I32x4", []), TCon ("I32x4", []))));
    ("simd_i32x4_select", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", []))))));
    ("simd_i32x4_any", Mono (TArrow (TCon ("I32x4", []), t_bool)));
    ("simd_i32x4_all", Mono (TArrow (TCon ("I32x4", []), t_bool)));
    ("simd_i32x4_first_set", Mono (TArrow (TCon ("I32x4", []), t_int)));
    ("simd_i32x4_add", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_sub", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_mul", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_min", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_max", Mono (TArrow (TCon ("I32x4", []), TArrow (TCon ("I32x4", []), TCon ("I32x4", [])))));
    ("simd_i32x4_shl", Mono (TArrow (TCon ("I32x4", []), TArrow (t_int, TCon ("I32x4", [])))));
    ("simd_i32x4_shr", Mono (TArrow (TCon ("I32x4", []), TArrow (t_int, TCon ("I32x4", [])))));
    ("simd_i32x4_sum", Mono (TArrow (TCon ("I32x4", []), t_int)));
    ("simd_i32x4_hmin", Mono (TArrow (TCon ("I32x4", []), t_int)));
    ("simd_i32x4_hmax", Mono (TArrow (TCon ("I32x4", []), t_int)));
    (* i64x2 *)
    ("simd_i64x2_splat", Mono (TArrow (t_int, TCon ("I64x2", []))));
    ("simd_i64x2_make", Mono (TArrow (t_int, TArrow (t_int, TCon ("I64x2", [])))));
    ("simd_i64x2_extract", Mono (TArrow (TCon ("I64x2", []), TArrow (t_int, t_int))));
    ("simd_i64x2_replace", Mono (TArrow (TCon ("I64x2", []), TArrow (t_int, TArrow (t_int, TCon ("I64x2", []))))));
    ("simd_i64x2_load", Mono (TArrow (TCon ("NativeIntArr", []), TArrow (t_int, TCon ("I64x2", [])))));
    ("simd_i64x2_store", Mono (TArrow (TCon ("NativeIntArr", []), TArrow (t_int, TArrow (TCon ("I64x2", []), TCon ("NativeIntArr", []))))));
    ("simd_i64x2_eq", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_lt", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_gt", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_and", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_or", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_xor", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_not", Mono (TArrow (TCon ("I64x2", []), TCon ("I64x2", []))));
    ("simd_i64x2_select", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", []))))));
    ("simd_i64x2_any", Mono (TArrow (TCon ("I64x2", []), t_bool)));
    ("simd_i64x2_all", Mono (TArrow (TCon ("I64x2", []), t_bool)));
    ("simd_i64x2_first_set", Mono (TArrow (TCon ("I64x2", []), t_int)));
    ("simd_i64x2_add", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_sub", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_mul", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_min", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_max", Mono (TArrow (TCon ("I64x2", []), TArrow (TCon ("I64x2", []), TCon ("I64x2", [])))));
    ("simd_i64x2_shl", Mono (TArrow (TCon ("I64x2", []), TArrow (t_int, TCon ("I64x2", [])))));
    ("simd_i64x2_shr", Mono (TArrow (TCon ("I64x2", []), TArrow (t_int, TCon ("I64x2", [])))));
    ("simd_i64x2_sum", Mono (TArrow (TCon ("I64x2", []), t_int)));
    ("simd_i64x2_hmin", Mono (TArrow (TCon ("I64x2", []), t_int)));
    ("simd_i64x2_hmax", Mono (TArrow (TCon ("I64x2", []), t_int)));
    (* u8x16 *)
    ("simd_u8x16_splat", Mono (TArrow (t_int, TCon ("U8x16", []))));
    ("simd_u8x16_make", Mono (TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TArrow (t_int, TCon ("U8x16", [])))))))))))))))))));
    ("simd_u8x16_extract", Mono (TArrow (TCon ("U8x16", []), TArrow (t_int, t_int))));
    ("simd_u8x16_replace", Mono (TArrow (TCon ("U8x16", []), TArrow (t_int, TArrow (t_int, TCon ("U8x16", []))))));
    ("simd_u8x16_load", Mono (TArrow (TCon ("NativeU8Arr", []), TArrow (t_int, TCon ("U8x16", [])))));
    ("simd_u8x16_store", Mono (TArrow (TCon ("NativeU8Arr", []), TArrow (t_int, TArrow (TCon ("U8x16", []), TCon ("NativeU8Arr", []))))));
    ("simd_u8x16_eq", Mono (TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TCon ("U8x16", [])))));
    ("simd_u8x16_lt", Mono (TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TCon ("U8x16", [])))));
    ("simd_u8x16_gt", Mono (TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TCon ("U8x16", [])))));
    ("simd_u8x16_and", Mono (TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TCon ("U8x16", [])))));
    ("simd_u8x16_or", Mono (TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TCon ("U8x16", [])))));
    ("simd_u8x16_xor", Mono (TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TCon ("U8x16", [])))));
    ("simd_u8x16_not", Mono (TArrow (TCon ("U8x16", []), TCon ("U8x16", []))));
    ("simd_u8x16_select", Mono (TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TArrow (TCon ("U8x16", []), TCon ("U8x16", []))))));
    ("simd_u8x16_any", Mono (TArrow (TCon ("U8x16", []), t_bool)));
    ("simd_u8x16_all", Mono (TArrow (TCon ("U8x16", []), t_bool)));
    ("simd_u8x16_first_set", Mono (TArrow (TCon ("U8x16", []), t_int)));
  ]

(* Shared source of truth for [Modules.Prelude_collision.check]'s two
   builtin-name inputs, used by every caller (bin/main.ml, the LSP's
   lsp/lib/analysis.ml) so they can never independently drift from what the
   typechecker itself treats as a builtin — see
   specs/plans/2026-08-13-prelude-entry-fn-name-collision.md §4.1/§4.2.
   [prelude_collision_builtin_names] excludes qualified forms (containing
   '.'): a user's bare top-level [fn] can never be named with a dot, so they
   could never collide with one anyway. *)
let prelude_collision_builtin_names : string list =
  List.filter_map (fun (name, _) -> if String.contains name '.' then None else Some name)
    builtin_bindings

(** Builtins whose signature names a type by its QUALIFIED spelling (today
    only [csv_next_row] : Int -> Csv.CsvRow, which the TIR needs qualified to
    find the niche-shaped typedef).  [infer_expr]'s EVar arm canonicalizes
    these at each use via [canon_qualified_tcons], exactly as [surface_ty]
    canonicalizes a written `Csv.CsvRow`; computed from [builtin_bindings]
    itself so a future builtin typed with a qualified name is covered with no
    list to maintain. *)
let qualified_type_builtins : StringSet.t =
  let rec mentions_qualified = function
    | TCon (n, args) -> String.contains n '.' || List.exists mentions_qualified args
    | TArrow (a, b) -> mentions_qualified a || mentions_qualified b
    | TTuple ts -> List.exists mentions_qualified ts
    | TRecord flds -> List.exists (fun (_, t) -> mentions_qualified t) flds
    | TLin (_, t) | TRefine (t, _, _) -> mentions_qualified t
    | _ -> false
  in
  List.fold_left (fun acc (name, sch) ->
      let ty = match sch with Mono t -> t | Poly (_, _, t) -> t in
      if mentions_qualified ty then StringSet.add name acc else acc)
    StringSet.empty builtin_bindings

(* [show]/[eq]/[compare]/[hash] are NOT in the list above — they are
   structural interface methods with their OWN type-directed dispatch
   ([builtin_interface_bindings]), and a bare top-level [fn] of the right
   ARITY legitimately participates in it (regression-tested by
   test/native/iface_method_collision.march). Only a WRONG-arity same-name
   function is a genuine collision — see Prelude_collision's doc comment. *)
let prelude_collision_iface_arities : (string * int) list =
  [ ("eq", 2); ("compare", 2); ("show", 1); ("hash", 1) ]

(** Builtins that accept a VARIABLE number of arguments.

    March builtin signatures are `Mono (TArrow ...)`, which is fixed-arity by
    construction: the callee's type is inferred from its name alone, before the
    argument list is in view.  This table is the exception, and it is
    consulted from [Typecheck]'s application rule -- the one place that knows
    the arity -- where an entry `(name, arg_ty, ret_ty, min_arity)` means
    "check every argument against [arg_ty] and yield [ret_ty], provided there
    are at least [min_arity] of them".

    A table rather than a hardcoded name in the inference core so that adding
    the next variadic builtin is a data change. The mechanism is deliberately
    narrow: no fixed prefix parameters, no polymorphism. Both would be
    straightforward to add here, and neither has a caller yet.

    Note what this does NOT need. Downstream of typechecking nothing is
    variadic: the application is typed at its actual arity, so [Lower], [Mono]
    and [Defun] see an ordinary n-argument builtin call. Only the LLVM emitter
    has to know, because the C side takes (count, array) rather than n
    arguments. *)
let variadic_builtins : (string * ty * ty * int) list = [
  ("string_concat_n", t_string, t_string, 2);
]

let variadic_builtin (name : string) : (ty * ty * int) option =
  match List.find_opt (fun (n, _, _, _) -> String.equal n name) variadic_builtins with
  | Some (_, a, r, k) -> Some (a, r, k)
  | None -> None

let builtin_types : (string * int) list =
  [ ("Int",    0); ("Float",  0); ("Bool",  0); ("String", 0);
    ("Char",   0); ("Byte",   0); ("Atom",  0); ("Unit",   0);
    ("List",   1); ("Option", 1); ("Array", 1); ("Set",    1); ("Seq",    1);
    ("TypedArray", 1);
    ("Result", 2); ("Map",    2);
    ("Pid",    1); ("Cap",    1); ("Future",1); ("Stream", 1);
    ("ActorCap", 1);
    ("Task",   1); ("WorkPool", 0); ("Node",   0);
    (* Vault(v) — ETS-like table handle, phantom in its ELEMENT type.
       ONE parameter, not the Vault(k, v) the design note sketched: keys are
       stringified by [vault_key_cstr] before they ever reach the table, so a
       key-type parameter buys no memory safety (a wrong-typed key is a silent
       MISS, never a value read at the wrong type) and costs real
       expressiveness — stdlib/config.march deliberately keys ONE table with
       both 2-tuples and 3-tuples, which no single [k] can describe. The value
       parameter is the one that closes the read-it-back-as-a-Pid hole. *)
    ("Vault",  1);
    ("ChildSpec", 0); ("SupervisorSpec", 0);
    ("Vector", 2); ("Matrix", 3); ("NDArray", 2);
    (* Tagged(X, T) — specialization tag constructor: phantom policy/width tags *)
    ("Tagged", 2);
    (* Alloc and Panic — future capability roots excluded from realtime contexts *)
    ("Alloc", 0); ("Panic", 0);
    (* Capability token types — used as arguments to Cap(X). *)
    ("IO",            0); ("IO.Console",    0); ("IO.FileSystem", 0);
    ("IO.FileRead",   0); ("IO.FileWrite",  0); ("IO.Network",    0);
    ("IO.NetConnect", 0); ("IO.NetListen",  0); ("IO.Process",    0);
    ("IO.Clock",      0); ("IO.Random",     0); ("IO.Database",   0);
    ("IO.Signal",     0);
    ("IO.Spawn",      0); ("IO.Mut",        0); ("IO.Telemetry",  0);
    ("IO.Foreign",    0); ("IO.Foreign.Blocking", 0); ("IO.NetConnect.TLS", 0);
    ("IO.Gpu", 0); ("IO.Gpu.Dispatch", 0); ("IO.Gpu.Readback", 0);
    ("IO.WebSocket",  0); ("IO.Registry",   0);
    (* RingBuf — mutable fixed-capacity circular buffer (non-sendable) *)
    ("RingBuf",       1);
    (* NativeArray opaque types — flat numeric arrays (P10) *)
    ("NativeIntArr",   0); ("NativeFloatArr", 0);
    ("NativeF32Arr",   0); ("NativeI32Arr",   0); ("NativeU8Arr", 0);
    (* Simd — explicit 128-bit SIMD vector types (F32x4/F64x2/I32x4/I64x2/U8x16).
       All arity 0, sendable (NOT added to non_sendable_types below). *)
    ("F32x4", 0); ("F64x2", 0); ("I32x4", 0); ("I64x2", 0); ("U8x16", 0);
    (* Runtime-originated local-monitor signal. These names are reserved by
       the compiled ABI; source declarations with the same exact shape (the
       native conformance fixture and, later, the actor stdlib surface) refine
       the same nominal entries rather than inventing per-module wire tags. *)
    ("DownReason", 0); ("Down", 1);
    (* Handle types (ocap phase 2, spec §6): opaque reference-counted boxes
       over a descriptor, made only by their module's open functions (the
       box primitives are stdlib-only). No implementation, so no `==`. Never
       a bare `Handle`: that name is the typestate Handle(r, s) of
       stdlib/handle.march, which is always_linear. *)
    ("File.Handle", 0); ("File.Dir", 0); ("Socket", 0); ("Listener", 0);
    ("Process", 0);
    (* Typed Actor.call (specs/2026-12-15-typed-actor-call-design.md): the
       reply channel a call handler's first parameter receives, and the value
       a call constructor builds. Printed `Reply(a)` / `Request(m, a)`. *)
    ("Actor.Reply", 1); ("Actor.Request", 2); ]

let () =
  List.iter (fun (n, _) -> Hashtbl.replace Typecheck_env.builtin_type_keys n ())
    builtin_types

(** Built-in constructor table for Option, Result, and List, which are
    pre-registered types.  User-declared types are added via [DType].
    Each constructor is registered under both its bare name ("Some") and its
    type-qualified name ("Option.Some") so that users can write either form. *)
let builtin_ctors : (string * ctor_info) list =
  let mk_var s = Ast.TyVar { txt = s; span = Ast.dummy_span } in
  let mk_ty name args = Ast.TyCon ({ txt = name; span = Ast.dummy_span }, args) in
  let mk_list_ty s = Ast.TyCon ({ txt = "List"; span = Ast.dummy_span }, [mk_var s]) in
  let some_ci  = { ci_type = "Option"; ci_params = ["a"];      ci_arg_tys = [mk_var "a"]; ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  let none_ci  = { ci_type = "Option"; ci_params = ["a"];      ci_arg_tys = []; ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  let ok_ci    = { ci_type = "Result"; ci_params = ["a"; "e"]; ci_arg_tys = [mk_var "a"]; ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  let err_ci   = { ci_type = "Result"; ci_params = ["a"; "e"]; ci_arg_tys = [mk_var "e"]; ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  let nil_ci   = { ci_type = "List";   ci_params = ["a"];      ci_arg_tys = []; ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  let cons_ci  = { ci_type = "List";   ci_params = ["a"];
                   ci_arg_tys = [mk_var "a"; mk_list_ty "a"]; ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  let normal_ci = { ci_type = "DownReason"; ci_params = []; ci_arg_tys = [];
                    ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  let killed_ci = { normal_ci with ci_type = "DownReason" } in
  let crash_ci = { normal_ci with ci_arg_tys = [mk_ty "String" []] } in
  let down_ci = { ci_type = "Down"; ci_params = ["a"];
                  ci_arg_tys = [mk_ty "Int" [];
                                mk_ty "Pid" [mk_var "a"];
                                mk_ty "DownReason" []];
                  ci_module = ""; ci_vis = Ast.Public; ci_is_actor_msg = false; ci_reply = None } in
  [ ("Some",        some_ci);  ("Option.Some", some_ci);
    ("None",        none_ci);  ("Option.None", none_ci);
    ("Ok",          ok_ci);    ("Result.Ok",   ok_ci);
    ("Err",         err_ci);   ("Result.Err",  err_ci);
    ("Nil",         nil_ci);   ("List.Nil",    nil_ci);
    ("Cons",        cons_ci);  ("List.Cons",   cons_ci);
    ("Normal",      normal_ci); ("DownReason.Normal", normal_ci);
    ("Killed",      killed_ci); ("DownReason.Killed", killed_ci);
    ("Crash",       crash_ci);  ("DownReason.Crash",  crash_ci);
    ("Down",        down_ci);   ("Down.Down",         down_ci);
  ]

(* Every type name the base environment can produce: the built-in type
   table, the built-in constructors' types, and every [TCon] head anywhere in
   a built-in signature (`CancelToken`, `TimerRef`, … are named only there).
   Derived, not hand-kept, so a new builtin signature is covered by
   construction. *)
let builtin_type_names : string list =
  let acc = Hashtbl.create 64 in
  let add n = Hashtbl.replace acc n () in
  let rec walk (t : ty) =
    match t with
    | TCon (n, args) -> add n; List.iter walk args
    | TArrow (a, b) -> walk a; walk b
    | TTuple ts -> List.iter walk ts
    | TRecord fs -> List.iter (fun (_, t) -> walk t) fs
    | TLin (_, t) | TRefine (t, _, _) -> walk t
    | TNatOp (_, a, b) -> walk a; walk b
    | TVar r -> (match !r with Link t -> walk t | Unbound _ -> ())
    | TNat _ | TChan _ | TError -> ()
  in
  let scheme = function Mono t -> walk t | Poly (_, _, t) -> walk t in
  List.iter (fun (n, _) -> add n) builtin_types;
  List.iter (fun (_, ci) -> add ci.ci_type) builtin_ctors;
  List.iter (fun (_, sc) -> scheme sc) builtin_bindings;
  List.iter (fun (_, sc) -> scheme sc) builtin_interface_bindings;
  List.sort compare (Hashtbl.fold (fun n () l -> n :: l) acc [])

(* The short names a user type must not share an identity with
   ([Typecheck_nominal.compute]'s [base]): every built-in type name, and the
   last segment of a qualified one that [canon_type_name] collapses to its
   bare spelling at a use (`Csv.CsvRow`).  A qualified name that is itself a
   key of [builtin_types] is never collapsed (`File.Handle`, the `IO.*`
   capabilities), so its last segment is free. *)
let base_type_short_names : (string, unit) Hashtbl.t =
  let t = Hashtbl.create 128 in
  List.iter (fun n ->
      match String.rindex_opt n '.' with
      | None -> Hashtbl.replace t n ()
      | Some i ->
        if not (List.mem_assoc n builtin_types) then
          Hashtbl.replace t (String.sub n (i + 1) (String.length n - i - 1)) ())
    builtin_type_names;
  t

let is_base_type_short_name (s : string) : bool = Hashtbl.mem base_type_short_names s

(** [Ast.unshadowable_builtins] with each alias's scheme: the builtin's own. *)
let unshadowable_builtin_bindings : (string * scheme) list =
  List.filter_map (fun (alias, bare) ->
      Option.map (fun sc -> (alias, sc)) (List.assoc_opt bare builtin_bindings))
    March_ast.Ast.unshadowable_builtins

let base_env errors type_map =
  let env = make_env errors type_map in
  let env = bind_vars builtin_bindings env in
  let env = bind_vars builtin_interface_bindings env in
  let env = bind_vars unshadowable_builtin_bindings env in
  { env with
    (* The builtins just bound ARE the gated bindings: only a later rebinding
       shadows one. *)
    gated_shadowed = StringSet.empty;
    types      = List.fold_left (fun m (k, v) -> StrMap.add k v m) StrMap.empty builtin_types;
    ctors      = List.fold_left (fun m (k, v) -> add_ctor k v m) StrMap.empty builtin_ctors;
    interfaces = List.fold_left (fun m (k, v) -> StrMap.add k v m) StrMap.empty builtin_interfaces;
    impls      = List.fold_left (fun m (k, v) ->
                   let lst = Option.value ~default:[] (StrMap.find_opt k m) in
                   (* Built-ins carry [dummy_span]; the coherence check reads it
                      to phrase a user-impl-over-builtin conflict specially. *)
                   StrMap.add k ((v, Ast.dummy_span, None, []) :: lst) m) StrMap.empty builtin_impls;
  }
