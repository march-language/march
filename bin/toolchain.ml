(** Toolchain plumbing for the March compiler driver.

    Three bands lifted verbatim out of [bin/main.ml] (Target A, task A1 of
    [specs/plans/2026-08-27-remaining-decomposition-targets.md]):

    - diagnostic rendering and the prelude-collision check;
    - executable / stdlib / runtime directory discovery and the stdlib
      AST cache ([load_stdlib]);
    - clang link flags, cross-compile sysroots and [ensure_runtime_so].

    None of it references a [main.ml] local, so it hoists as a block with no
    reordering.  [main.ml] reaches all of it through [open Toolchain]. *)

(* Decode URL-safe base64 (with or without padding) to bytes.
 * Returns Some bytes_string on success, None on invalid input. *)

(* Reject a bare top-level function name shared between prelude.march and the
   entry module BEFORE the two decl lists are concatenated below (or, at the
   two other call sites, wherever the equivalent concatenation happens for
   that pipeline). Both are unwrapped into bare, unqualified declarations
   (see [load_stdlib_file] and [desugar_module]'s [~is_entry] default), and
   Prelude's own functions call each other unqualified, so an entry-module
   function sharing one of those names silently replaces it program-wide —
   confirmed to produce, depending on how the two definitions' types happen
   to line up: a misattributed runtime arity error, a compiled SIGBUS with no
   diagnostic, or a fully silent no-op. See
   specs/plans/2026-08-13-prelude-entry-fn-name-collision.md.

   [stdlib_decls] is the FULL concatenated stdlib list, not just prelude's —
   passing the whole thing is correct and not just convenient: every stdlib
   file other than prelude.march keeps its wrapping [DMod], so only
   prelude's members ever appear as a bare top-level [DFn] in this list; the
   checker is blind to everything else in it. *)
(* The compiler's own builtin-name tables — [print] and friends have NO
   corresponding March-source [DFn] anywhere (eval.ml injects them directly
   as [VBuiltin] values), so [Prelude_collision]'s DFn-vs-DFn check cannot
   see a collision with them on its own; it needs this list. Sourced from
   the SAME table the typechecker itself resolves ordinary builtin calls
   against, so this can never drift from what the compiler actually treats
   as a builtin. Sourced from [Typecheck.prelude_collision_builtin_names]/
   [Typecheck.prelude_collision_iface_arities] — the SAME shared values the
   LSP's own [lsp/lib/analysis.ml] uses, so the two can never independently
   drift from each other or from what the typechecker treats as a builtin. *)
let check_no_prelude_collision_decls ~(stdlib_decls : March_ast.Ast.decl list)
    (entry_decls : March_ast.Ast.decl list) : unit =
  let errors = March_errors.Errors.create () in
  March_modules.Prelude_collision.check ~prelude_decls:stdlib_decls
    ~ordinary_builtin_names:March_typecheck.Typecheck.prelude_collision_builtin_names
    ~iface_method_arities:March_typecheck.Typecheck.prelude_collision_iface_arities
    ~entry_decls errors;
  if March_errors.Errors.has_errors errors then begin
    (* The standard renderer, against the file the span points into
       (plan §X5: no raw `file:line:col: error:` lines). *)
    List.iter (fun (d : March_errors.Errors.diagnostic) ->
        let f = d.span.March_ast.Ast.file in
        let src = try In_channel.with_open_bin f In_channel.input_all with _ -> "" in
        Printf.eprintf "%s\n\n\n" (March_errors.Errors.render_diagnostic ~src ~filename:f d)
      ) (March_errors.Errors.sorted errors);
    exit 1
  end

let check_no_prelude_collision ~(stdlib_decls : March_ast.Ast.decl list)
    (entry : March_ast.Ast.module_) : unit =
  check_no_prelude_collision_decls ~stdlib_decls entry.March_ast.Ast.mod_decls

(* [find_substring ~needle haystack] returns the index of the first
   occurrence of [needle] in [haystack], or [None]. Small local helper so
   [dedupe_cap_hints] below doesn't reach for a regex library over one fixed
   marker string. *)
let find_substring ~needle haystack =
  let nl = String.length needle and hl = String.length haystack in
  let rec go i =
    if i + nl > hl then None
    else if String.sub haystack i nl = needle then Some i
    else go (i + 1)
  in
  if nl = 0 then Some 0 else go 0

(* Presentation-only de-duplication of the capability diagnostics: the
   typechecker's Check 1b (lib/typecheck/typecheck.ml, an Error) and
   Cap_infer's call-site hint (lib/refinecheck/cap_infer.ml, a Hint) both
   name the same missing capability once Cap_infer's call-chain work landed
   — see specs/progress/2026-08-10-capability-diagnostic-duplication.md.
   Their "add `needs X`" clauses are now byte-for-byte redundant, but the
   hint's trailing "reached from `main`: …" chain is genuinely new
   information the error doesn't carry. So: when a Hint tagged
   `cap_needs:<cap>` names a capability already covered by an Error/Warning
   in the SAME module, trim the hint down to just the chain (dropping the
   now-redundant prefix); when there is no chain to show, drop the hint
   entirely rather than print a sentence that says nothing the error hasn't
   already said.

   Matching used to be exact-span-plus-exact-code equality, which relied on
   Check 1b emitting one error per (cap, call-site span) — an exact mirror
   of Cap_infer's own per-call hint. Task 5
   (specs/progress/2026-08-13-aggregate-missing-needs-diagnostics.md)
   collapsed Check 1b to ONE error per module, carrying every missing
   capability in a comma-joined `cap_needs:<c1>,<c2>,...` code and reporting
   only the FIRST offending span — so a hint for the SECOND (or later)
   offending capability no longer shares a span, or an exact code, with the
   error that already covers it, and survived as an orphan duplicate. Fixed
   by matching on capability-SET membership (parsed out of the comma-joined
   code, not re-derived) plus the owning module (parsed out of each
   message via a fixed marker, the same technique already used for the
   chain suffix below) rather than requiring the span or the whole code
   string to match exactly.

   Both passes are tagged via the `code` field (not by re-parsing each
   other's prose for the CAPABILITY) specifically so cap matching stays
   robust to independent wording changes on either side; the chain suffix is
   split off via [Cap_infer.chain_marker], the one constant Cap_infer
   exports for this purpose. The MODULE name still has to come from the
   message text (neither diagnostic carries a structured module field), via
   fixed markers scoped to each emitter's own known phrasing — the same
   "parse via anchor, not by guessing" discipline the chain marker already
   established, just applied to a second anchor.

   This is deliberately scoped to THIS file: it changes only what the
   combined single-file compiler pipeline renders. [Cap_infer.check_module]
   itself is untouched and keeps emitting the hint's full text
   unconditionally — its direct-call unit tests in test/test_compiler.ml
   pin exactly that standalone contract for any caller (e.g. tooling that
   runs Cap_infer without this file's Check 1b) that invokes it without
   going through this pipeline. *)
let dedupe_cap_hints (diags : March_errors.Errors.diagnostic list)
    : March_errors.Errors.diagnostic list =
  let module E = March_errors.Errors in
  let cap_needs_code (d : E.diagnostic) =
    let c = d.E.code in
    if E.Code.slug_of c = E.Code.cap_needs && String.length c > 10 then Some c
    else None
  in
  let caps_of_code code =
    let rest = String.sub code 10 (String.length code - 10) in
    String.split_on_char ',' rest
  in
  (* The text right after [marker] up to the next backtick, e.g.
     [name_after ~marker:"bodies in `" "function bodies in `M` call ..."]
     is ["M"]. Returns [None] if [marker] isn't found or isn't followed by a
     closing backtick — deliberately conservative: a missed match just means
     the hint isn't suppressed, never a wrong suppression. *)
  let name_after ~marker message =
    match find_substring ~needle:marker message with
    | None -> None
    | Some i ->
      let start = i + String.length marker in
      let rest = String.sub message start (String.length message - start) in
      (match find_substring ~needle:"`" rest with
       | Some j -> Some (String.sub rest 0 j)
       | None -> None)
  in
  (* Check 1b's aggregated error ("... prints, but module `M` declares no
     `needs X`"; "function bodies in `M` call builtins that require ..."
     before F1). Check 1's per-Cap(X)-parameter error: "`Cap(X)` used
     in module `M` but ...". The anchors are tried in turn — a diagnostic's
     message matches at most one of them. *)
  let error_module (d : E.diagnostic) =
    match name_after ~marker:"bodies in `" d.E.message with
    | Some m -> Some m
    | None ->
      (match name_after ~marker:"used in module `" d.E.message with
       | Some m -> Some m
       (* The use-site form: "the `Inc` handler of actor `A` prints, but
          module `M` declares no `needs X`" (diagnostics plan F1). *)
       | None -> name_after ~marker:"but module `" d.E.message)
  in
  (* Cap_infer's hint: "call to `f` requires `needs X` — add `needs X` to
     module `M`...". *)
  let hint_module (d : E.diagnostic) = name_after ~marker:"to module `" d.E.message in
  (* Every (module, capability) pair already covered by some Error/Warning
     in the diagnostic list. *)
  let strong : (string * string * E.diagnostic) list =
    List.concat_map (fun (d : E.diagnostic) ->
        match d.E.severity, cap_needs_code d with
        | (E.Error | E.Warning), Some code ->
          (match error_module d with
           | Some m -> List.map (fun c -> (m, c, d)) (caps_of_code code)
           | None -> [])
        | _ -> [])
      diags
  in
  let strong_caps = List.map (fun (m, c, _) -> (m, c)) strong in
  (* A covered hint's chain is folded into the error that covers it, as a
     note (plan §X7: one report, its chain inside it), rather than kept as a
     separate HINT that repeats the error's caret. *)
  let chain_notes : (E.diagnostic * string) list ref = ref [] in
  let kept = List.filter_map
    (fun (d : E.diagnostic) ->
       match d.E.severity, cap_needs_code d with
       | E.Hint, Some code ->
         let covered =
           (* [cap_subsumes parent child]: the ERROR's capability is the
              parent (it's the broader `needs` a fix would add), the HINT's
              capability is the child (the narrower one the call actually
              triggers) — e.g. an error covering `IO` subsumes a hint for
              `IO.FileWrite`. Getting this backwards would suppress hints
              for capabilities the error does NOT actually cover. *)
           match caps_of_code code, hint_module d with
           | [ hint_cap ], Some m ->
             List.exists
               (fun (em, error_cap) ->
                  em = m && March_caps.Cap_lattice.cap_subsumes error_cap hint_cap)
               strong_caps
           | _ -> false
         in
         if not covered then Some d
         else begin
           let marker = March_refinecheck.Cap_infer.chain_marker in
           (match find_substring ~needle:marker d.E.message, caps_of_code code,
                  hint_module d with
            | Some i, [ hint_cap ], Some m ->
              let chain_start = i + String.length marker in
              let chain =
                String.sub d.E.message chain_start
                  (String.length d.E.message - chain_start)
              in
              (match List.find_opt (fun (em, ec, _) ->
                   em = m && March_caps.Cap_lattice.cap_subsumes ec hint_cap) strong with
               | Some (_, _, err) ->
                 let note = "reached from `main`: " ^ chain in
                 if not (List.exists (fun (e, n) -> e == err && n = note) !chain_notes) then
                   chain_notes := (err, note) :: !chain_notes
               | None -> ())
            | _ -> ());
           None
         end
       | _ -> Some d)
    diags
  in
  List.map (fun (d : E.diagnostic) ->
      match List.filter_map (fun (e, n) -> if e == d then Some n else None) !chain_notes with
      | [] -> d
      (* An error that already labels each call on the way (the X7 trace a
         merged grant finding brings) shows the chain as spans; the prose
         chain would say it twice. *)
      | _ when List.exists (fun (l : E.label) ->
          find_substring ~needle:" calls `" l.E.lbl_message <> None) d.E.labels -> d
      | ns -> { d with E.notes = d.E.notes @ List.rev ns })
    kept

let b64_decode_pubkey b64 =
  let tbl = Array.make 256 (-1) in
  let chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=" in
  String.iteri (fun i c -> tbl.(Char.code c) <- i) chars;
  let s = String.map (function '-' -> '+' | '_' -> '/' | c -> c) b64 in
  let s = match String.length s mod 4 with
    | 2 -> s ^ "=="
    | 3 -> s ^ "="
    | _ -> s in
  let n = String.length s in
  if n = 0 || n mod 4 <> 0 then None
  else begin
    let buf = Buffer.create (n / 4 * 3) in
    let ok = ref true in
    let i = ref 0 in
    while !i < n && !ok do
      let v0 = tbl.(Char.code s.[!i]) in
      let v1 = tbl.(Char.code s.[!i+1]) in
      let v2 = tbl.(Char.code s.[!i+2]) in
      let v3 = tbl.(Char.code s.[!i+3]) in
      if v0 < 0 || v1 < 0 || v2 < 0 || v3 < 0 then ok := false
      else begin
        Buffer.add_char buf (Char.chr ((v0 lsl 2) lor (v1 lsr 4)));
        if s.[!i+2] <> '=' then
          Buffer.add_char buf (Char.chr (((v1 land 0xf) lsl 4) lor (v2 lsr 2)));
        if s.[!i+3] <> '=' then
          Buffer.add_char buf (Char.chr (((v2 land 0x3) lsl 6) lor v3))
      end;
      i := !i + 4
    done;
    if not !ok then None
    else begin
      let bytes = Buffer.contents buf in
      if String.length bytes <> 32 then None
      else begin
        let hex = String.concat "" (List.init 32 (fun j ->
          Printf.sprintf "%02x" (Char.code bytes.[j]))) in
        Some hex
      end
    end
  end

(** Create [dir] and every missing parent, ignoring races.

    [Unix.mkdir] is NOT recursive, and every cache-writing site here catches
    only [EEXIST].  So on a machine — or under a HOME override — where
    [~/.cache] does not already exist, [ENOENT] on the missing parent escaped
    to the enclosing handler and SILENTLY DISABLED the cache: a
    "could not save the stdlib typecheck cache" warning ahead of the program's
    own output (which also corrupted [--emit-core-ast]'s one-document contract)
    and a full stdlib re-parse and re-typecheck on every single invocation.
    See specs/progress/2026-08-27-stdlib-cache-mkdir-not-recursive.md.

    [EEXIST] is ignored rather than pre-checked because the cache directory is
    shared across concurrent sessions: two racing processes must both succeed.
    Any other error is left to the caller's handler — a cache that genuinely
    cannot be created should still degrade to "no cache", not crash. *)
let rec mkdir_p (dir : string) : unit =
  if dir <> "" && dir <> "/" && dir <> Filename.current_dir_name
     && not (Sys.file_exists dir) then begin
    mkdir_p (Filename.dirname dir);
    try Unix.mkdir dir 0o755
    with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

(* ------------------------------------------------------------------ *)
(* Stdlib loader                                                       *)
(* ------------------------------------------------------------------ *)

(** Resolve an executable name to an absolute path.
    If the name already contains a slash it is used as-is (after resolving
    relative to CWD).  Otherwise PATH is searched.  Falls back to the raw
    name if nothing is found. *)
let resolve_exe_path name =
  if String.contains name '/' then
    (* relative or absolute path — resolve against CWD *)
    if String.length name > 0 && name.[0] = '/' then name
    else Filename.concat (Sys.getcwd ()) name
  else begin
    let path_dirs =
      match Sys.getenv_opt "PATH" with
      | None   -> ["/usr/local/bin"; "/usr/bin"; "/bin"]
      | Some p -> String.split_on_char ':' p
    in
    match List.find_opt (fun d ->
        let p = Filename.concat d name in
        Sys.file_exists p && not (Sys.is_directory p)
      ) path_dirs with
    | Some d -> Filename.concat d name
    | None   -> name
  end

(** A real stdlib directory always contains [prelude.march] (every
    [stdlib_file_list] below starts with it). Gating on that, rather than
    just "a directory with this name exists", avoids a false match on an
    unrelated same-named directory — e.g. `test/stdlib/` holds the stdlib
    test suite's `test_*.march` fixtures, not the real stdlib, and a bare
    [Sys.file_exists] can't tell them apart when the compiler is invoked
    with CWD = `test/`. *)
let looks_like_stdlib_dir d =
  Sys.file_exists d && Sys.is_directory d
  && Sys.file_exists (Filename.concat d "prelude.march")

(** Locate the stdlib directory.
    Resolution order:
    1. MARCH_STDLIB environment variable (explicit override)
    2. Paths relative to the resolved march executable:
       - bin/../stdlib          (source-tree / opam switch layout)
       - bin/../../stdlib       (nested build layout)
       - bin/../../../stdlib    (dune's _build/default/bin/ layout, exe invoked
                                  with a CWD other than the project root)
       - bin/../share/march/stdlib  (installed share layout)
    3. "stdlib" relative to CWD (works when running from the March repo root) *)
let find_stdlib_dir () =
  match Sys.getenv_opt "MARCH_STDLIB" with
  | Some p when Sys.file_exists p -> Some p
  | _ ->
    let exe_path = resolve_exe_path Sys.executable_name in
    let exe_dir  = Filename.dirname exe_path in
    let candidates = [
      (* Exe-relative candidates — work regardless of CWD *)
      Filename.concat exe_dir "../stdlib";
      Filename.concat exe_dir "../../stdlib";
      Filename.concat exe_dir "../../../stdlib";
      (* Installed share layout: bin/../share/march/stdlib or bin/../share/march *)
      Filename.concat exe_dir "../share/march/stdlib";
      Filename.concat exe_dir "../share/march";
      (* CWD-relative fallback — works when invoked from the March repo root *)
      "stdlib";
    ] in
    List.find_opt looks_like_stdlib_dir candidates

(** A file that is itself part of the compiler's OWN shipped standard
    library (e.g. `stdlib/list.march`) legitimately defines top-level names
    -- `reverse`, `to_string`, and others -- that match Prelude's
    internally-called set. That's only a real collision when the file is
    loaded as a NAMESPACED dependency (`List.reverse`, never flattened) is
    NOT what's happening -- and the one case where it isn't is invoking the
    compiler directly on a stdlib source file's own path, which flattens it
    as the entry (see [check_no_prelude_collision] below) purely as an
    artifact of the single-file CLI contract. No real user's own entry file
    ever lives under the compiler's own stdlib directory, so skipping the
    check exactly there costs no real coverage. (Concretely: CI's
    `--refine-report` obligation-count ratchet runs `--check
    stdlib/list.march` directly to measure the stdlib's own contract
    surface, and `List`'s real `reverse`/`fold_left` would otherwise trip
    the same collision this file's own internal calls rely on being
    intentional, not a bug.) *)
(* Matched by BASENAME against the stdlib manifest, not by resolving
   [filename]'s directory against [find_stdlib_dir]'s result: the compiler
   binary resolves its OWN stdlib exe-relative (typically a staged
   `_build/default/stdlib` copy), which does not share a physical directory
   with a source-tree-relative CLI argument like `stdlib/list.march` even
   though both name the same module — confirmed live, the path-comparison
   version of this check never fired for exactly that reason. The manifest
   (`Stdlib_manifest.all_known`) is the authoritative "is this a real
   shipped stdlib module" answer regardless of which copy's directory it
   was actually read from. *)
let is_shipped_stdlib_file filename =
  List.mem (Filename.basename filename) March_modules.Stdlib_manifest.all_known

(** Locate a file under the project's `runtime/` directory (e.g.
    "march_runtime.c"), independent of CWD.
    Mirrors [find_stdlib_dir]'s exe-relative resolution order:
      1. bin/../runtime/<name>        (source-tree / opam switch layout)
      2. bin/../../runtime/<name>     (nested build layout)
      3. bin/../../../runtime/<name>  (dune's _build/default/bin/ layout,
                                        exe invoked with a CWD other than
                                        the project root)
      4. runtime/<name> relative to CWD (works when running from the repo root)
    Every call site previously tried only (2)+(3)+CWD-relative, which meant
    the exe-relative candidates never covered the actual `_build/default/bin/
    main.exe` layout dune produces — resolvable only via the CWD-relative
    fallback, so a `march --compile` invoked from any other directory failed
    with "cannot find runtime/march_runtime.c" even though the sources were
    right there, three levels up from the exe.

    [runtime_dir] resolves the directory ONCE (anchored on march_runtime.c) and
    hands it to the CAS via [Cas.set_runtime_dir], so the cache key digests the
    very sources this process compiles.  Before that, cas.ml resolved its own
    candidate list cwd-FIRST: with cwd at the repo root and the exe under
    _build/default/bin/, the key digested ./runtime/*.c while clang compiled
    _build/default/runtime/*.c, and editing a runtime source could print
    `compiled <out> (cached)` for a binary containing none of the new code.
    MARCH_RUNTIME_DIR overrides the search, mirroring MARCH_STDLIB.

    A candidate is preferred only when it is COMPLETE: it has a sources.list
    and every `core` and `codec` file that manifest names.  Having march_runtime.c is not
    enough.  A dune rule that lists individual runtime files as deps (the
    @vault-scale runners in test/dune) stages a partial _build/default/runtime,
    and every link list here guards optional files with an existence check, so
    a partial directory silently built a runtime .so without march_nacl.c or
    tweetnacl.c.  The REPL's cached stdlib prelude then failed to dlopen
    (undefined march_ed25519_seed_keypair) and was recompiled, ~25 s, in every
    session.  A directory with no sources.list at all is still accepted as a
    last resort, so a layout that ships none keeps working. *)
let runtime_dir_complete d =
  Sys.file_exists (Filename.concat d "march_runtime.c") &&
  let manifest = Filename.concat d "sources.list" in
  Sys.file_exists manifest &&
  (try
     In_channel.with_open_text manifest In_channel.input_all
     |> String.split_on_char '\n'
     |> List.for_all (fun line ->
         match String.split_on_char ' ' (String.trim line)
               |> List.filter (( <> ) "") with
         | file :: ("core" | "codec") :: _ when file.[0] <> '#' ->
           Sys.file_exists (Filename.concat d file)
         | _ -> true)
   with Sys_error _ -> false)

let runtime_dir : string option Lazy.t = lazy (
  let candidates =
    match Sys.getenv_opt "MARCH_RUNTIME_DIR" with
    | Some d when d <> "" -> [d]
    | _ ->
      let exe_dir = Filename.dirname (resolve_exe_path Sys.executable_name) in
      [ Filename.concat exe_dir "../runtime";
        Filename.concat exe_dir "../../runtime";
        Filename.concat exe_dir "../../../runtime";
        "runtime" ]
  in
  let dir =
    match List.find_opt runtime_dir_complete candidates with
    | Some _ as d -> d
    | None ->
      List.find_opt
        (fun d -> Sys.file_exists (Filename.concat d "march_runtime.c"))
        candidates
  in
  (match dir with
   | Some d -> March_cas.Cas.set_runtime_dir d
   | None -> ());
  dir)

let find_runtime_file name =
  let in_runtime_dir =
    match Lazy.force runtime_dir with
    | Some d ->
      let p = Filename.concat d name in
      if Sys.file_exists p then Some p else None
    | None -> None
  in
  match in_runtime_dir with
  | Some _ as found -> found
  | None ->
    (* The resolved directory does not hold this particular file (e.g. a JS
       runtime .mjs shipped in a different layout) — fall back to the original
       per-name scan rather than failing. *)
    let exe_dir = Filename.dirname (resolve_exe_path Sys.executable_name) in
    List.find_opt Sys.file_exists [
      Filename.concat exe_dir (Filename.concat "../runtime" name);
      Filename.concat exe_dir (Filename.concat "../../runtime" name);
      Filename.concat exe_dir (Filename.concat "../../../runtime" name);
      Filename.concat "runtime" name;
    ]

(** Parse a stdlib source file and return its top-level declarations.
    Each stdlib file is a single [mod Name do ... end] wrapper.
    - For "prelude.march": the inner declarations are returned directly,
      so they land in the user module's top-level scope.
    - For all other files: the whole [DMod] is returned, so the module
      is accessible as e.g. [Option.is_some]. *)
let load_stdlib_file path =
  let src =
    try
      let ic = open_in path in
      let n = in_channel_length ic in
      let buf = Bytes.create n in
      really_input ic buf 0 n;
      close_in ic;
      Bytes.to_string buf
    with Sys_error _ -> ""
  in
  if src = "" then []
  else
    let fatal diags =
      List.iter (fun d ->
        Printf.eprintf "%s\n%!"
          (March_errors.Errors.render_diagnostic ~src ~filename:path d)) diags;
      Printf.eprintf
        "This is a stdlib source file, so this is a compiler-installation \
         problem rather than something wrong with your program.\n%!";
      exit 1
    in
    let parsed =
      match March_parser.Parse.module_ ~filename:path src with
      | Ok m -> m
      | Error diags ->
        (* A stdlib file that does not parse is FATAL, not a skipped module.
           This used to print one unbannered line to stderr and return [], so
           loading continued with the module silently absent — and the failure
           the user actually saw was `Unknown module \`Session\`` from the
           typechecker, pointing nowhere near the real cause. The stderr line
           was easy to miss: it is emitted before the program's own
           diagnostics and carries no `-- ERROR --` banner, so it reads as
           noise rather than as the error.

           There is no situation in which continuing without a stdlib module
           is what the user wants — the manifest test already treats an
           UNLISTED module as a correctness bug (silent miscompilation at a
           niche-eligible type), and a listed-but-unparseable one is strictly
           worse. So render the real parse error, at the real position in the
           real file, through the same banner renderer user files get, and
           exit. *)
        fatal diags
    in
    (try
       let m = parsed in
       let basename = Filename.basename path in
       (* prelude.march's own members are unwrapped into global scope below
          (matching TIR's entry-module unwrapping), so its bare intra-module
          calls must NOT be qualified with "Prelude." — is_entry:true (the
          default) keeps them bare, consistent with every other file. Every
          other stdlib file keeps its own top-level mod name as part of every
          member's qualified name (Module.member), so is_entry:false here. *)
       let m = March_desugar.Desugar.desugar_module
                 ~is_entry:(basename = "prelude.march") m in
       if basename = "prelude.march" then
         (* Unwrap the outer mod so prelude functions are in global scope *)
         (match m.March_ast.Ast.mod_decls with
          | [March_ast.Ast.DMod (_, _, inner_decls, _)] -> inner_decls
          | decls -> decls)
       else
         (* Wrap in a DMod so names are accessible as Module.name *)
         [March_ast.Ast.DMod (m.March_ast.Ast.mod_name,
                              March_ast.Ast.Public,
                              m.March_ast.Ast.mod_decls,
                              March_ast.Ast.dummy_span)]
     with
     (* Desugar reports some user-facing errors as [ParseError] too. *)
     | March_errors.Errors.ParseError (msg, hint, pos) ->
       fatal [March_errors.Errors.parse_error_diagnostic_at
                ~filename:path ?hint ~src ~msg pos]
     | exn ->
       Printf.eprintf "[stdlib] error in %s: %s\n%!" path (Printexc.to_string exn); [])

(* The manifest moved to lib/modules/stdlib_manifest.ml so a test can assert it
   is exhaustive over stdlib/ — a file missing from it miscompiles silently at a
   concrete niche-eligible type.  See that module's header. *)
let stdlib_file_list = March_modules.Stdlib_manifest.stdlib_file_list

(** Stdlib modules only loaded for --target js builds.
    These have externs with no native C symbols, so including them in native/JIT
    builds would cause dlopen(RTLD_NOW) to fail at link time. *)
let js_only_stdlib_file_list = March_modules.Stdlib_manifest.js_only_stdlib_file_list

(** Read all stdlib source files and compute a hash of their contents.
    Returns (stdlib_dir, source_hash, file_paths). *)
let stdlib_source_hash ?(for_js=false) () =
  match find_stdlib_dir () with
  | None -> None
  | Some stdlib_dir ->
    let file_list =
      if for_js then stdlib_file_list @ js_only_stdlib_file_list
      else stdlib_file_list
    in
    let paths = List.map (Filename.concat stdlib_dir) file_list in
    let buf = Buffer.create (256 * 1024) in
    List.iter (fun path ->
      try
        let ic = open_in path in
        let n = in_channel_length ic in
        let bytes = Bytes.create n in
        really_input ic bytes 0 n;
        close_in ic;
        Buffer.add_bytes buf bytes
      with Sys_error _ -> ()
    ) paths;
    let hash = Digest.to_hex (Digest.string (Buffer.contents buf)) in
    Some (stdlib_dir, hash, paths)

(** The last [load_stdlib] result in this process, with what determines it:
    the stdlib directory, the content digest of its files, and [for_js] (the
    compiler build is fixed for the process).  [stdlib_decls_identity] uses it
    to key caches on the load instead of marshalling the decls. *)
let last_stdlib_load : (string * March_ast.Ast.decl list) option ref = ref None

(** A digest that determines [decls] when they are the last [load_stdlib]
    result or a filtering of it (the callers drop shadowed modules), checked
    element by element by physical identity: the load's identity plus the
    positions dropped.  [None] for anything else. *)
let stdlib_decls_identity (decls : March_ast.Ast.decl list) : string option =
  match !last_stdlib_load with
  | None -> None
  | Some (ident, loaded) ->
    let rec go i loaded passed dropped =
      match loaded, passed with
      | _, [] ->
        Some (List.rev_append dropped (List.mapi (fun k _ -> i + k) loaded))
      | l :: ls, p :: ps when l == p -> go (i + 1) ls ps dropped
      | _ :: ls, _ -> go (i + 1) ls passed (i :: dropped)
      | [], _ :: _ -> None
    in
    Option.map (fun dropped ->
        Digest.to_hex (Digest.string
          (ident ^ "\x00" ^ String.concat "," (List.map string_of_int dropped))))
      (go 0 loaded decls [])

(** Load all stdlib modules and return their declarations, to be
    prepended to the user module before evaluation.
    Uses a content-hash-keyed cache of parsed+desugared ASTs. *)
let load_stdlib ?(for_js=false) () =
  let file_list =
    if for_js then stdlib_file_list @ js_only_stdlib_file_list
    else stdlib_file_list
  in
  match stdlib_source_hash ~for_js () with
  | None -> []
  | Some (stdlib_dir, source_hash, _) ->
    (* Provenance for the stdlib-only builtin gate: everything under this
       directory is the stdlib's, whatever spelling later names it (the AST
       cache below stamps spans with the directory the populating process
       used, and [note_stdlib_decls] records those; the root covers an entry
       file named under this directory by another path). *)
    March_typecheck.Typecheck_builtins.stdlib_realpath :=
      (fun f -> try Some (Unix.realpath f) with _ -> None);
    March_typecheck.Typecheck_builtins.note_stdlib_root stdlib_dir;
    (* The same provenance qualifies every stdlib actor's glue name
       ([Desugar_actor_names]: [Anchor] -> [Topology__Anchor]), so an app
       actor may share a stdlib actor's name. *)
    March_desugar.Desugar_actor_names.is_stdlib_file :=
      March_typecheck.Typecheck_builtins.file_is_stdlib;
    let home = (try Sys.getenv "HOME" with Not_found -> ".") in
    let cache_dir = Filename.concat home ".cache/march" in
    let short_hash = String.sub source_hash 0 16 in
    (* The compiler's own identity is part of the key.  This blob is a
       Marshal of March_ast.Ast.decl list: if the AST type changes shape while
       the stdlib SOURCE does not, a content-only key still hits, and
       unmarshalling a stale blob into the new type is undefined behaviour —
       observed as a SIGSEGV on every input, with no diagnostic. *)
    let build_id = String.sub (Lazy.force March_cas.Cas.compiler_identity) 0 12 in
    (* The stdlib DIRECTORY is part of the key too.  The blob is a Marshal of
       parsed declarations, and every span in it carries the ABSOLUTE path of
       the file it came from.  Keyed on source bytes and compiler alone, two
       checkouts with the same stdlib text and the same compiler build -- two
       worktrees, which the shared dune cache makes byte-identical -- shared
       ONE blob, and whichever populated it first stamped its own paths into
       the other's AST.

       That was not cosmetic.  Everything downstream is keyed on these
       declarations (the tcenv caches and the JIT's stdlib prelude digest the
       marshaled decls), so the foreign paths propagated faithfully into a
       prelude compiled from them, and under the REPL/JIT on macOS
       `Path.is_absolute("/etc")` returned false.  Swapping ONLY this blob into
       an otherwise clean cache reproduced it; a fresh parse did not
       (specs/progress/2026-09-18-stdlib-ast-cache-keyed-on-its-directory.md).
       Deterministic while the shared cache held the wrong blob, and invisible
       once it did not, which is why the bug looked like it came and went with
       unrelated edits. *)
    let dir_tag =
      String.sub (Digest.to_hex (Digest.string stdlib_dir)) 0 8 in
    let cache_path = Filename.concat cache_dir
      ("stdlib_ast_" ^ build_id ^ "_" ^ dir_tag ^ "_" ^ short_hash ^ ".bin") in
    (* The blob holds the DESUGARED stdlib, from which desugar has already
       stripped the author-written refinement messages into
       [March_ast.Refine_msg]'s table, so the stdlib's entries are stored
       beside the decls and put back on a hit. *)
    let stdlib_paths = List.map (Filename.concat stdlib_dir) file_list in
    let load_ident =
      String.concat "\x00" [ stdlib_dir; source_hash; string_of_bool for_js ] in
    (* Cache hit: unmarshal parsed ASTs *)
    match (try
      if Sys.file_exists cache_path then begin
        let ic = open_in_bin cache_path in
        let data : March_ast.Ast.decl list * (March_ast.Ast.span * string) list =
          Marshal.from_channel ic in
        close_in ic;
        Some data
      end else None
    with _ -> None) with
    | Some (decls, refine_msgs) ->
      March_ast.Refine_msg.restore ~files:stdlib_paths refine_msgs;
      March_typecheck.Typecheck_builtins.note_stdlib_decls decls;
      last_stdlib_load := Some (load_ident, decls);
      decls
    | None ->
      (* Cache miss: parse all files, then cache *)
      let decls = List.concat_map (fun name ->
          load_stdlib_file (Filename.concat stdlib_dir name)
        ) file_list in
      (try
        mkdir_p cache_dir;
        (* Write-to-temp + rename: the cache dir is shared across concurrent
           sessions; a reader must never see a half-written Marshal blob. *)
        let tmp = Printf.sprintf "%s.%d.tmp" cache_path (Unix.getpid ()) in
        let oc = open_out_bin tmp in
        Marshal.to_channel oc
          (decls, March_ast.Refine_msg.entries_for ~files:stdlib_paths) [];
        close_out oc;
        Sys.rename tmp cache_path
      with _ -> ());
      (* Register these declarations' files as the stdlib's BEFORE any
         typecheck sees them: the stdlib-only builtin gate
         (the resolution-time gate in [Typecheck.infer_expr]) exempts a declaration by
         its span's file, and every path that typechecks the stdlib (compile,
         `march test`, `march check`, the REPL and its JIT, warm-cache) loads
         it here. *)
      March_typecheck.Typecheck_builtins.note_stdlib_decls decls;
      last_stdlib_load := Some (load_ident, decls);
      decls

(* BLAKE3 for the runtime .so (march_blake3.c, which march_reload.c uses to
   recompute cap_root with the same algorithm as March_cas.Blake3).  The .so
   compiles the portable implementation vendored under runtime/third_party/
   blake3, exactly as the compiled driver does (bin/main.ml), and links NO
   host libblake3.

   It used to splice in March_cas.Blake3_flags, the flags lib/cas/discover.ml
   probed on the machine that BUILT the compiler.  On a release build that is
   a static `/opt/homebrew/lib/libblake3.a`, baked into the binary; on a user's
   Mac without that archive (Homebrew blake3 >= 1.8 ships only the dylib)
   every interpreter-mode FFI run failed with "failed to compile runtime .so".
   Build-machine paths must never reach a link done on the user's machine.
   (March_cas.Blake3_flags still links the compiler's own OCaml stubs.) *)
let blake3_vendored_files = [
  "third_party/blake3/blake3.c";
  "third_party/blake3/blake3_dispatch.c";
  "third_party/blake3/blake3_portable.c";
]

(* Only the portable backend is vendored; turn every SIMD backend off so
   blake3_dispatch.c references none of them.  Same set as bin/main.ml. *)
let blake3_vendored_defines =
  " -DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2"
  ^ " -DBLAKE3_NO_AVX512 -DBLAKE3_USE_NEON=0"

(* musl removed the ucontext family from libc.  runtime/march_scheduler.c uses
   getcontext/makecontext/swapcontext for its green threads, and musl's
   <ucontext.h> declares them (so the COMPILE succeeds) while providing no
   definitions — the failure is at LINK time, with "undefined reference to
   getcontext".  Alpine and the other musl distros ship the implementations in
   a separate libucontext, so on musl the link needs an explicit -lucontext.

   glibc has these in libc and has no libucontext, so this must not be emitted
   there.  musl is detected by its dynamic loader, /lib/ld-musl-<arch>.so.1,
   which every musl distro installs under that exact name; there is no
   __MUSL__-style predefined macro to test instead.

   Emitted only when a libucontext is actually present: on a musl box without
   it, adding the flag would replace the (accurate) "undefined reference to
   getcontext" with a less informative "cannot find -lucontext". *)
let is_musl_host () =
  match Sys.readdir "/lib" with
  | entries ->
    Array.exists (fun f ->
        String.length f > 8 && String.sub f 0 8 = "ld-musl-") entries
  | exception Sys_error _ -> false

let ucontext_link_flags () =
  if not (Sys.unix && is_musl_host ()) then ""
  else
    let dirs = [ "/usr/lib"; "/lib"; "/usr/local/lib" ] in
    let present =
      List.exists (fun d ->
          Sys.file_exists (Filename.concat d "libucontext.a")
          || Sys.file_exists (Filename.concat d "libucontext.so")) dirs in
    if present then " -lucontext" else ""

(* ── Cross-compile target sysroot (OpenSSL/TLS + zlib/gzip) ─────────────────
   A cross Linux main binary CANNOT defer undefined symbols the way a .so can,
   so the cross-linker needs TARGET copies of libssl/libcrypto/libz (+ headers)
   at link time — not just at runtime.  These live in a per-arch cache populated
   by scripts/fetch-cross-sysroot.sh, extracted from Debian bookworm packages so
   the soname/ABI matches the deploy image (debian:bookworm-slim).  See
   specs/2026-07-04-cross-compile-linux-hot-deploy-design.md §5. *)

(** The cache/override directory that holds a target sysroot for [arch]
    ("amd64" | "arm64").  Resolution order:
      1. MARCH_CROSS_SYSROOT_<ARCH>  (arch-specific override)
      2. MARCH_CROSS_SYSROOT         (single dir — used as-is for the built arch)
      3. ~/.cache/march/cross-sysroot/linux-<arch>  (fetch-script cache)
    Returns the first directory that both exists and contains lib/libssl.so.3
    (a well-formed sysroot), else None. *)
let cross_sysroot_dir (arch : string) : string option =
  let well_formed d =
    Sys.file_exists (Filename.concat d "lib/libssl.so.3")
    && Sys.file_exists (Filename.concat d "lib/libcrypto.so.3")
    && Sys.file_exists (Filename.concat d "lib/libz.so.1")
    && Sys.file_exists (Filename.concat d "include/openssl/ssl.h")
  in
  let candidates =
    let upper = String.uppercase_ascii arch in
    (match Sys.getenv_opt ("MARCH_CROSS_SYSROOT_" ^ upper) with
     | Some d -> [d] | None -> [])
    @ (match Sys.getenv_opt "MARCH_CROSS_SYSROOT" with
       | Some d -> [d] | None -> [])
    @ (let home = (try Sys.getenv "HOME" with Not_found -> ".") in
       [Filename.concat home
          (Printf.sprintf ".cache/march/cross-sysroot/linux-%s" arch)])
  in
  List.find_opt well_formed candidates

(** Short digest of a sysroot's three .so files (by content), folded into the CAS
    key so re-fetching a different OpenSSL/zlib version invalidates cached cross
    binaries.  Empty string if the sysroot is missing (the build errors out
    before caching anyway). *)
let cross_sysroot_digest (dir : string) : string =
  let buf = Buffer.create 64 in
  List.iter (fun so ->
      let p = Filename.concat dir ("lib/" ^ so) in
      (try Buffer.add_string buf (Digest.to_hex (Digest.file p))
       with _ -> ()))
    ["libssl.so.3"; "libcrypto.so.3"; "libz.so.1"];
  String.sub (Digest.to_hex (Digest.string (Buffer.contents buf))) 0 12

(** arch string ("amd64"/"arm64") for a LinuxGnu target, for sysroot lookup. *)
let linux_arch_str = function
  | March_tir.Llvm_emit.(LinuxGnu { arch = X86_64; _ }) -> Some "amd64"
  | March_tir.Llvm_emit.(LinuxGnu { arch = Arm64; _ })  -> Some "arm64"
  | _ -> None

(* Every cached .so in ~/.cache/march is compiled to a pid-suffixed temp and
   renamed into place.  On macOS the linker stamps LC_ID_DYLIB with the path
   the file was BUILT at, i.e. the now-deleted "<name>.<pid>.tmp" — and every
   later dylib linked against it records that dead path as its dependency, so
   a fresh process can no longer dlopen the dependent (the JIT stdlib prelude
   silently fell back to a full recompile on every REPL/--jit start).  Stamp
   the ID with the path the file actually lands at instead.  Linux ld records
   the link-line path (or DT_SONAME) and needs nothing here.

   -Xlinker rather than -Wl,: clang splits a -Wl, argument on COMMAS, so a
   cache path containing one (a home directory named "Doe, J", say) would be
   torn into two bogus linker arguments and fail the link outright. *)
(** How many compiles to run at once: the CPU count, at least 1. *)
let parallel_jobs () =
  match Sys.getenv_opt "MARCH_BUILD_JOBS" with
  | Some s when (try int_of_string s > 0 with _ -> false) -> int_of_string s
  | _ -> max 1 (Domain.recommended_domain_count ())

(** Run the shell [cmds] with at most [jobs] at a time; the exit code of the
    first that failed, or 0. *)
let run_parallel ~jobs (cmds : string list) : int =
  let running = Hashtbl.create jobs in
  let failed = ref 0 in
  let reap () =
    let (pid, st) = Unix.wait () in
    if Hashtbl.mem running pid then begin
      Hashtbl.remove running pid;
      let rc = match st with Unix.WEXITED n -> n | _ -> 1 in
      if rc <> 0 && !failed = 0 then failed := rc
    end in
  List.iter (fun cmd ->
      while Hashtbl.length running >= jobs do reap () done;
      let pid = Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; cmd |]
          Unix.stdin Unix.stdout Unix.stderr in
      Hashtbl.replace running pid ())
    cmds;
  while Hashtbl.length running > 0 do reap () done;
  !failed

(** Build the runtime .so that [flags_sig] describes (a `clang -shared ...`
    command naming every C source) into [out].  One clang invocation compiles
    its sources one after another, which made the first REPL start on a new
    toolchain wait the sum of every runtime file's compile; instead compile
    each source to an object in parallel and link those, with the same flags.
    The cache key is [flags_sig], so the artifact's identity is unchanged.
    (Paths are split on spaces, as the single command always did.) *)
let build_runtime_so ~flags_sig ~link_extra ~out : int =
  let words = String.split_on_char ' ' flags_sig |> List.filter (fun w -> w <> "") in
  let sources = List.filter (fun w -> Filename.check_suffix w ".c") words in
  let flags = List.filter (fun w -> not (Filename.check_suffix w ".c")) words in
  match flags with
  | clang :: rest when List.length sources > 1 ->
    let compile_flags = List.filter (fun w -> w <> "-shared") rest in
    let obj_dir = out ^ ".objs" in
    (try Unix.mkdir obj_dir 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
    let objs = List.mapi (fun i src ->
        Filename.concat obj_dir
          (Printf.sprintf "%d_%s.o" i (Filename.remove_extension (Filename.basename src))))
        sources in
    let compiles = List.map2 (fun src obj ->
        Printf.sprintf "%s -c %s %s -o %s 2>&1" clang (String.concat " " compile_flags) src obj)
        sources objs in
    let cleanup () =
      List.iter (fun o -> try Sys.remove o with Sys_error _ -> ()) objs;
      (try Unix.rmdir obj_dir with Unix.Unix_error _ -> ()) in
    let rc = run_parallel ~jobs:(parallel_jobs ()) compiles in
    let rc =
      if rc <> 0 then rc
      else Sys.command (Printf.sprintf "%s %s %s%s -o %s 2>&1"
                          clang (String.concat " " rest) (String.concat " " objs) link_extra out) in
    cleanup ();
    rc
  | _ -> Sys.command (Printf.sprintf "%s%s -o %s 2>&1" flags_sig link_extra out)


let install_name_flag (final_path : string) : string =
  if Sys.file_exists "/System/Library/CoreServices"
  then Printf.sprintf " -Xlinker -install_name -Xlinker %s"
         (Filename.quote final_path)
  else ""

(** Pre-compile the C runtime to a shared library.
    Cached at ~/.cache/march/libmarch_runtime_<hash>.so, where <hash> covers
    every C source/header that goes into the build plus the clang flags.

    The cache directory is SHARED across worktrees and concurrent sessions,
    so the artifact name must be a pure function of its inputs and the write
    must be atomic (compile to a pid-suffixed temp, then rename).  The old
    scheme — one fixed "libmarch_runtime.so" invalidated by the mtime of
    march_runtime.c alone — let two worktrees with diverged runtimes
    ping-pong overwrite each other's binary (ABI mismatch → wrong symbols →
    hangs/crashes in whichever session dlopen'd the other's build), and a
    reader could dlopen a half-written .so mid-compile.
    Returns the path to the .so. *)
let ensure_runtime_so () =
  let home = Sys.getenv "HOME" in
  let dot_cache = Filename.concat home ".cache" in
  let cache_dir = Filename.concat dot_cache "march" in
  (* Create parent directories recursively *)
  mkdir_p cache_dir;
  (* Find runtime source *)
  let runtime_c_opt = find_runtime_file "march_runtime.c" in
  match runtime_c_opt with
  | None ->
    (* No sources (e.g. installed binary without a source tree): fall back
       to the newest cached runtime .so from a previous run, if any. *)
    let cached =
      (try Sys.readdir cache_dir with Sys_error _ -> [||])
      |> Array.to_list
      |> List.filter (fun f ->
          String.length f > 16
          && String.sub f 0 16 = "libmarch_runtime"
          && Filename.check_suffix f ".so")
      |> List.map (Filename.concat cache_dir)
      |> List.sort (fun a b ->
          compare (Unix.stat b).Unix.st_mtime (Unix.stat a).Unix.st_mtime)
    in
    (match cached with
     | newest :: _ -> newest
     | [] -> failwith "march: cannot find runtime/march_runtime.c")
  | Some runtime_c ->
    let runtime_dir = Filename.dirname runtime_c in
    (* Note: -lpthread not needed on macOS (pthreads are in libSystem). *)
    let http_c     = Filename.concat runtime_dir "march_http.c" in
    let extras_c   = Filename.concat runtime_dir "march_extras.c" in
    let compress_c = Filename.concat runtime_dir "march_compress.c" in
    (* Every codec member, always: this .so serves any program the REPL
       runs, so a codec whose library is missing is built as its
       not-available stub (-DMARCH_ZSTD_STUB / -DMARCH_BROTLI_STUB below),
       which the compiled driver never does (static-output design, D3). *)
    let codec_files =
      Printf.sprintf "%s%s"
        (if Sys.file_exists (Filename.concat runtime_dir "march_compress_zstd.c")
         then " " ^ Filename.concat runtime_dir "march_compress_zstd.c" else "")
        (if Sys.file_exists (Filename.concat runtime_dir "march_compress_brotli.c")
         then " " ^ Filename.concat runtime_dir "march_compress_brotli.c" else "") in
    let opt_file f = if Sys.file_exists f then Printf.sprintf " %s" f else "" in
    let sched_c   = Filename.concat runtime_dir "march_scheduler.c" in
    let ffi_c     = Filename.concat runtime_dir "march_ffi.c" in
    let sha1_c    = Filename.concat runtime_dir "sha1.c" in
    let base64_c  = Filename.concat runtime_dir "base64.c" in
    let extra_files =
      (if Sys.file_exists http_c then
        let simd_c    = Filename.concat runtime_dir "march_http_parse_simd.c" in
        let resp_c    = Filename.concat runtime_dir "march_http_response.c" in
        let io_c      = Filename.concat runtime_dir "march_http_io.c" in
        let evloop_c  = Filename.concat runtime_dir "march_http_evloop.c" in
        let udp_c     = Filename.concat runtime_dir "march_udp.c" in
        let tls_c     = Filename.concat runtime_dir "march_tls.c" in
        Printf.sprintf " %s %s %s%s%s%s%s%s%s%s%s%s" http_c sha1_c base64_c
          (opt_file simd_c) (opt_file sched_c) (opt_file resp_c)
          (opt_file io_c) (opt_file evloop_c ^ opt_file (Filename.concat runtime_dir "march_hpack.c") ^ opt_file (Filename.concat runtime_dir "march_h2_frame.c") ^ opt_file (Filename.concat runtime_dir "march_h2_conn.c")) (opt_file udp_c) (opt_file tls_c ^ opt_file (Filename.concat runtime_dir "march_tls_session.c") ^ opt_file (Filename.concat runtime_dir "march_tls_server.c") ^ opt_file (Filename.concat runtime_dir "march_https.c") ^ opt_file (Filename.concat runtime_dir "march_https_tls.c")) (opt_file extras_c)
          (opt_file compress_c ^ codec_files)
      else
        (* march_extras.c unconditionally references base64_encode (base64.c) and
           sha1 (sha1.c), so they must be linked whenever march_extras.c is —
           independent of the HTTP stack. Without this, a build tree that has
           march_extras.c but not march_http.c (e.g. a native test rule that
           lists extras as a dep but not http) fails to link with undefined
           _base64_encode / _sha1. opt_file-guarded so absent files are skipped. *)
        Printf.sprintf "%s%s%s%s%s" (opt_file sched_c) (opt_file extras_c)
          (opt_file compress_c ^ codec_files) (opt_file base64_c) (opt_file sha1_c))
      ^ (opt_file ffi_c)
      ^ (opt_file (Filename.concat runtime_dir "march_hcr_identity.c")) (* HCR target identity *)
      ^ (opt_file (Filename.concat runtime_dir "march_dispatch.c"))  (* HCR dispatch table *)
      ^ (opt_file (Filename.concat runtime_dir "march_trace.c"))  (* R8 trace sessions *)
      ^ (opt_file (Filename.concat runtime_dir "march_reload.c"))    (* HCR reload server *)
      ^ (opt_file (Filename.concat runtime_dir "march_shell.c"))     (* shell listener: signed EVAL of fragments *)
      ^ (opt_file (Filename.concat runtime_dir "march_blake3.c"))    (* BLAKE3 for server-side cap_root recompute *)
      ^ (if Sys.file_exists (Filename.concat runtime_dir "march_blake3.c")
         then String.concat ""
             (List.map (fun f -> opt_file (Filename.concat runtime_dir f))
                blake3_vendored_files)
         else "")                                                    (* its vendored portable BLAKE3 *)
      ^ (opt_file (Filename.concat runtime_dir "march_cap_lattice.c")) (* cap subsumption/normalize for ACTIVATE4 admission *)
      ^ (opt_file (Filename.concat runtime_dir "tweetnacl.c"))        (* ed25519 for ACTIVATE verification; was missing from the cross-compile list (check-runtime-sources.sh caught it) *)
      ^ (opt_file (Filename.concat runtime_dir "march_nacl.c"))       (* ed25519_* / x25519 builtins over tweetnacl.c *)
      ^ (opt_file (Filename.concat runtime_dir "pqc.c"))              (* vendored ML-KEM-768 / ML-DSA-65 (third_party/) *)
      ^ (opt_file (Filename.concat runtime_dir "march_pqc.c"))        (* mlkem768_* / mldsa65_* builtins over pqc.c *)
      ^ (opt_file (Filename.concat runtime_dir "march_ctx_escape.c"))  (* ~H contextual escapers; referenced by march_extras.c *)
      ^ (opt_file (Filename.concat runtime_dir "march_handle.c"))  (* handle boxes; referenced by march_runtime.c *)
      ^ (opt_file (Filename.concat runtime_dir "march_file_beneath.c"))  (* File.Dir: opens beneath a directory fd *)
      ^ (opt_file (Filename.concat runtime_dir "march_remote_registry.c"))  (* L4 remote registry *)
      ^ (opt_file (Filename.concat runtime_dir "march_monitor_registry.c")) (* dist monitor registry *)
      ^ (opt_file (Filename.concat runtime_dir "march_observe.c")) (* observe socket *)
      ^ (opt_file (Filename.concat runtime_dir "march_observe_snapshot.c")) (* observe verbs *)
      ^ (opt_file (Filename.concat runtime_dir "march_observe_debug.c")) (* signed debug verbs *)
      ^ (opt_file (Filename.concat runtime_dir "march_sig.c")) (* deploy-key signatures, nonces, audit log *)
      ^ (opt_file (Filename.concat runtime_dir "march_authority.c")) (* the run-time authority's policy (ocap p4) *)
      ^ (opt_file (Filename.concat runtime_dir "march_h3_host.c"))  (* http_server_set_http3, likewise a stub *)
      ^ (opt_file (Filename.concat runtime_dir "march_quic.c"))  (* quic_* builtins, without -DMARCH_QUIC: stubs that say no *)
      ^ (opt_file (Filename.concat runtime_dir "march_reclaim.c"))  (* epoch reclamation of dead procs; referenced by march_scheduler.c *)
    in
    (* OpenSSL flags: needed when march_tls.c is included. *)
    let tls_c = Filename.concat runtime_dir "march_tls.c" in
    let openssl_flags =
      if not (Sys.file_exists tls_c) then ""
      else
        let dirs = [
          "/opt/homebrew/opt/openssl@3";
          "/opt/homebrew/opt/openssl";
          "/usr/local/opt/openssl@3";
          "/usr/local/opt/openssl";
          "/usr/include/openssl";
        ] in
        let found = List.fold_left (fun acc d ->
          match acc with
          | Some _ -> acc
          | None ->
            let hdr = Filename.concat d "include/openssl/ssl.h" in
            if Sys.file_exists hdr then Some d else None
        ) None dirs in
        match found with
        | Some d ->
          Printf.sprintf " -I%s/include -L%s/lib -lssl -lcrypto" d d
        | None ->
          (* Try pkg-config *)
          if Sys.command "pkg-config --exists openssl 2>/dev/null" = 0 then
            " -lssl -lcrypto"
          else ""
    in
    let evloop_flag =
      let evloop_c = Filename.concat runtime_dir "march_http_evloop.c" in
      (* Event-loop HTTP server is opt-in: it runs handlers on non-blocking
         loop threads that cannot perform blocking I/O (e.g. a synchronous DB
         connect), which hangs DB-backed apps. Default to thread-per-connection
         (blocking sockets, works on any worker thread); set MARCH_HTTP_EVLOOP=1
         to opt back into the event-loop server. *)
      if Sys.file_exists evloop_c
         && (try Sys.getenv "MARCH_HTTP_EVLOOP" = "1" with Not_found -> false)
      then " -DMARCH_HTTP_USE_EVLOOP" else ""
    in
    (* Compression flags: always link -lz (system zlib), optionally zstd/brotli *)
    let compress_flags =
      if not (Sys.file_exists compress_c) then ""
      else begin
        let zstd_flags =
          if Sys.file_exists "/opt/homebrew/include/zstd.h" then
            " -I/opt/homebrew/include -L/opt/homebrew/lib -lzstd"
          else if Sys.file_exists "/usr/include/zstd.h" then
            " -lzstd"
          else " -DMARCH_ZSTD_STUB"
        in
        let brotli_flags =
          if Sys.file_exists "/opt/homebrew/include/brotli/encode.h" then
            " -I/opt/homebrew/include -L/opt/homebrew/lib -lbrotlienc -lbrotlidec"
          else if Sys.file_exists "/usr/include/brotli/encode.h" then
            " -lbrotlienc -lbrotlidec"
          else " -DMARCH_BROTLI_STUB"
        in
        Printf.sprintf " -lz%s%s" zstd_flags brotli_flags
      end
    in
    let so_dbg_flag = if Sys.getenv_opt "MARCH_DEBUG_RUNTIME" <> None then " -g" else "" in
    let so_san_flag =
      if Sys.getenv_opt "MARCH_SANITIZE" <> None then " -fsanitize=address,undefined" else ""
    in
    (* BLAKE3: march_blake3.c (linked alongside march_reload.c so the reload
       server can recompute cap_root) builds against the vendored sources
       listed above; see [blake3_vendored_files]. *)
    let blake3_c = Filename.concat runtime_dir "march_blake3.c" in
    let blake3_flags =
      if Sys.file_exists blake3_c then blake3_vendored_defines else "" in
    (* Content key: digests of every C input (the .c files named in the
       command plus every header in runtime/) and the full flag string.
       Identical inputs across worktrees share one artifact; any divergence
       gets its own filename instead of overwriting a shared one. *)
    let ucontext_flags = ucontext_link_flags () in
    let flags_sig = Printf.sprintf
      "clang -shared -O2 -fno-strict-aliasing -fwrapv -fPIC -msse4.2 -Wno-unused-command-line-argument%s%s%s -I%s %s%s%s%s%s%s"
      evloop_flag so_dbg_flag so_san_flag runtime_dir runtime_c extra_files openssl_flags compress_flags blake3_flags ucontext_flags in
    let key_buf = Buffer.create 256 in
    Buffer.add_string key_buf flags_sig;
    (* Not part of [flags_sig] itself: the -install_name argument is the .so
       path, which is derived from this very key.  Version-stamp it instead so
       caches built before the fix (whose LC_ID_DYLIB is a dead .tmp path) get
       a new key and are rebuilt rather than silently reused. *)
    Buffer.add_string key_buf "|install_name=v1";
    let c_inputs =
      runtime_c ::
      (String.split_on_char ' ' extra_files
       |> List.filter (fun s -> s <> "" && Filename.check_suffix s ".c")) in
    let h_inputs =
      (try Sys.readdir runtime_dir with Sys_error _ -> [||])
      |> Array.to_list
      |> List.filter (fun f -> Filename.check_suffix f ".h")
      |> List.sort String.compare
      |> List.map (Filename.concat runtime_dir) in
    (* The vendored BLAKE3 headers live one directory down, out of the scan
       above; key on them too. *)
    let h_inputs = h_inputs @ List.filter Sys.file_exists
        (List.map (Filename.concat runtime_dir)
           [ "third_party/blake3/blake3.h"; "third_party/blake3/blake3_impl.h" ]) in
    List.iter (fun p ->
        Buffer.add_string key_buf p;
        try Buffer.add_string key_buf (Digest.to_hex (Digest.file p))
        with Sys_error _ -> ())
      (c_inputs @ h_inputs);
    let key = String.sub (Digest.to_hex (Digest.string (Buffer.contents key_buf))) 0 16 in
    let so_path = Filename.concat cache_dir ("libmarch_runtime_" ^ key ^ ".so") in
    if not (Sys.file_exists so_path) then begin
      (* Compile to a pid-suffixed temp and rename into place: rename(2) is
         atomic on the same filesystem, so a concurrent session can never
         dlopen a half-written .so, and same-key racers converge on
         identical bytes regardless of who wins the rename. *)
      let tmp = Printf.sprintf "%s.%d.tmp" so_path (Unix.getpid ()) in
      let rc = build_runtime_so ~flags_sig ~link_extra:(install_name_flag so_path) ~out:tmp in
      if rc <> 0 then begin
        (try Sys.remove tmp with Sys_error _ -> ());
        failwith (Printf.sprintf "march: failed to compile runtime .so (clang exit %d)" rc)
      end;
      (try Sys.rename tmp so_path
       with Sys_error _ -> (try Sys.remove tmp with Sys_error _ -> ()))
    end;
    so_path
