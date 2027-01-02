(** March cross-file import resolver — shared between the compiler entry
    point (bin/main.ml), the REPL (lib/repl/repl.ml), and the LSP
    (lsp/lib/analysis.ml).

    This is the single source of truth for module resolution.  It resolves
    explicit [import]/[alias] declarations by filename convention AND
    auto-discovers every .march file reachable through the library search
    path, indexing modules by their DECLARED name — so a module like
    [Bastion.Channel] living in [channel.march] resolves the same way for
    `forge check`, the REPL, and editor diagnostics. *)

(** Convert a single CamelCase segment to snake_case.
    E.g. "HttpClient" → "http_client", "Router" → "router" *)
let camel_to_snake name =
  let buf = Buffer.create (String.length name + 4) in
  String.iteri (fun i c ->
    if i > 0 && c >= 'A' && c <= 'Z' then begin
      Buffer.add_char buf '_';
      Buffer.add_char buf (Char.lowercase_ascii c)
    end else
      Buffer.add_char buf (Char.lowercase_ascii c)
  ) name;
  Buffer.contents buf

(** Convert a possibly-dotted module name to a relative file path.
    Single segment: "HttpClient" → "http_client.march"
    Dotted:         "MyApp.Router" → "my_app/router.march"
                    "MyApp.Templates.Layout" → "my_app/templates/layout.march" *)
let module_name_to_filename name =
  let parts = String.split_on_char '.' name in
  let snake_parts = List.map camel_to_snake parts in
  String.concat Filename.dir_sep snake_parts ^ ".march"

(** Whether [mod_name] is a module the bundled stdlib serves — used only to
    SUPPRESS "module not found" for imports that resolve from the stdlib
    (which is loaded separately, never through this file resolver).

    Derived from the stdlib directory itself: a name counts when some
    [stdlib/*.march] file declares it as its top-level `mod`
    ([Module_registry.find_stdlib_file]).  It used to be a hand-kept name
    list, and that list drifted: it named 58 modules while the stdlib
    declares 142, so `use Yaml.*`, `use Toml.*`, `use UUID.*`, `use Xml.*`
    and 81 more reported "Module `Yaml` not found (looked for `yaml.march`
    in the source directory)" in any plain `march` run whose directory held
    no same-named file (specs/progress/2026-12-19-use-yaml-toml-module-not-found.md).
    It also carried names the stdlib never declared (nine Depot* modules of
    the third-party `depot` package, "URI", "Uuid"), which only suppressed
    genuine diagnostics.

    [legacy_stdlib_module_names] is that old list, verbatim, and has two
    remaining jobs; it is not the source of truth, so do not extend it.
    - Fallback: consulted only when no stdlib directory can be found at
      all, so a toolchain that cannot locate its stdlib behaves as before
      rather than rejecting every stdlib import.  The stdlib directory comes
      from [Module_registry.find_stdlib_dir], whose candidate list differs
      from [Toolchain.find_stdlib_dir] (bin/) and the LSP's own finder;
      where only those find it, this silently falls back to the list and
      `use Yaml.*` is "not found" again.
    - Names whose user module is looked for only at its conventional path
      ([user_provides] in [resolve_imports]): `use Config` takes the user's
      `config.march` when a search directory holds one that declares
      `mod Config`, and says so ([stdlib_module_replaced]).  The tree is never
      scanned for them, as it is for the other stdlib names: a stray
      `mod List` in some other file under the source directory
      (test/native/entry_module_named_list.march under test/) must not
      replace `List` for every program there
      (specs/progress/2026-12-19-legacy-stdlib-name-user-module-never-preferred.md). *)
let legacy_stdlib_module_names =
  [ "List"; "Map"; "Set"; "Array"; "Queue"; "String"; "Option"; "Result"
  ; "Math"; "Enum"; "BigInt"; "Decimal"; "DateTime"; "Duration"; "Bytes"; "Json"
  ; "Regex"; "Csv"; "File"; "Dir"; "Path"; "Http"; "HttpClient"
  ; "HttpServer"; "HttpTransport"; "WebSocket"; "Process"; "Logger"
  ; "Flow"; "Actor"; "Sort"; "Hamt"; "Seq"; "Iterable"; "IOList"
  ; "Random"; "Stats"; "Plot"; "Prelude"; "DataFrame"; "Test"
  ; "Vault"; "Uri"
  ; "Config"; "Crypto"; "Env"; "Channel"; "PubSub"
  ; "ChannelServer"; "ChannelSocket"; "Presence"; "Tls"; "Uuid"
  ; "Tuple"; "Char"; "OrderedMap"; "SortedSet"; "Range" ]

(** Stdlib modules no user module may replace: the prelude, the stdlib's own
    impls and the code the compiler generates (`derive`, string interpolation,
    endpoints) call them by name.  A user module of that name used to take the
    stdlib's place on MARCH_LIB_PATH, and the program then failed inside code
    the user never wrote ("`List(Int)` does not implement interface `Eq`").
    Now it is refused ([stdlib_module_reserved]) and the stdlib's stays.  The
    entry file's own `mod List` is not affected: its declarations are the
    program's top level and never replace a module. *)
let reserved_stdlib_modules = [ "List"; "Map"; "Option"; "Result"; "String" ]

(* Memo of [is_stdlib_module], keyed by (stdlib dir, name): the answer reads
   the stdlib file, and the stdlib does not change under a running process. *)
let stdlib_module_memo : (string * string, bool) Hashtbl.t = Hashtbl.create 64

let is_stdlib_module mod_name =
  match March_modules.Module_registry.find_stdlib_dir () with
  | None -> List.mem mod_name legacy_stdlib_module_names
  | Some dir ->
    let key = (dir, mod_name) in
    match Hashtbl.find_opt stdlib_module_memo key with
    | Some b -> b
    | None ->
      let b = March_modules.Module_registry.find_stdlib_file mod_name <> None in
      Hashtbl.replace stdlib_module_memo key b;
      b

(** All non-empty dotted prefixes of [names], LONGEST first, down to the
    single leading segment. E.g. [["A"; "B"; "C"]] -> [["A.B.C"; "A.B"; "A"]].
    Used to disambiguate a dotted [use]/[alias] path (see [import_refs]). *)
let dotted_prefixes (names : string list) : string list =
  let rec aux acc = function
    | [] -> List.rev acc
    | l -> aux (String.concat "." l :: acc) (List.rev (List.tl (List.rev l)))
  in
  aux [] names

(** Collect [(candidate_names, span)] for each DUse/DAlias in [decls],
    recursing into nested DMod blocks so that imports written inside
    `mod Foo do import Bar ... end` are also resolved.

    [candidate_names] lists every dotted prefix of the written path, longest
    first: a dotted path like `use A.B` is syntactically ambiguous between
    TWO distinct multi-file patterns that both use the same `Outer.Inner`
    spelling —
    (1) a top-level module literally named "A.B", living in its own file per
        the "one mod per file" convention (`module_name_to_filename` maps it
        to `a/b.march`), or
    (2) a submodule `B` nested inside a single file's `mod A do mod B do
        ... end end`, where only "A" is an actual file on disk.
    [load_refs] tries each candidate against the search path and loads the
    first one that resolves to a real file, so both patterns work without
    the writer having to know (or the parser being able to tell) which one
    a given `use`/`alias` path is. *)
let rec import_refs decls =
  List.concat_map (function
    | March_ast.Ast.DUse (ud, sp) ->
      (match ud.March_ast.Ast.use_path with
       | [] -> []
       | segs ->
         let names = List.map (fun (n : March_ast.Ast.name) -> n.March_ast.Ast.txt) segs in
         [(dotted_prefixes names, sp)])
    | March_ast.Ast.DAlias (ad, sp) ->
      (match ad.March_ast.Ast.alias_path with
       | [] -> []
       | segs ->
         let names = List.map (fun (n : March_ast.Ast.name) -> n.March_ast.Ast.txt) segs in
         [(dotted_prefixes names, sp)])
    | March_ast.Ast.DMod (_, _, inner_decls, _) ->
      import_refs inner_decls
    | _ -> []
  ) decls

(** A module that must NEVER be pruned by reachability analysis: its decls
    have GLOBAL effect (typeclass instances, interfaces, protocols, FFI
    symbols, derived instances, state-machine transitions) that other modules
    can use WITHOUT textually naming this module, so dropping it would break
    dispatch / linking even though no reference names it.  Recurses into
    nested [DMod] blocks. *)
let rec has_global_effect_decl decls =
  List.exists (function
    | March_ast.Ast.DImpl _ | March_ast.Ast.DInterface _
    | March_ast.Ast.DDeriving _ | March_ast.Ast.DTransitions _
    | March_ast.Ast.DProtocol _ | March_ast.Ast.DExtern _
    | March_ast.Ast.DDescribe _ | March_ast.Ast.DTest _
    | March_ast.Ast.DSetup _ | March_ast.Ast.DSetupAll _ -> true
    | March_ast.Ast.DMod (_, _, inner, _) -> has_global_effect_decl inner
    | _ -> false) decls

(** Names a module makes available that OTHER modules can reference WITHOUT
    naming this module — its type names and their data constructors (March
    registers constructors program-wide, so `Foo(1)` can resolve to a ctor of a
    module the caller never names).  Used, alongside the module's own name, as a
    reachability anchor so such a module is not wrongly pruned.  Recurses into
    nested [DMod] blocks. *)
let rec provided_anchor_names decls =
  List.concat_map (function
    | March_ast.Ast.DType (_, tn, _, td, _)
    | March_ast.Ast.DAlwaysLinearType (_, _, tn, _, td, _) ->
      tn.March_ast.Ast.txt ::
      (match td with
       | March_ast.Ast.TDVariant variants ->
         List.map (fun (v : March_ast.Ast.variant) -> v.var_name.March_ast.Ast.txt) variants
       | _ -> [])
    | March_ast.Ast.DMod (_, _, inner, _) -> provided_anchor_names inner
    | _ -> []) decls

(** Over-approximate the set of module-name tokens textually referenced in
    [text]: every maximal run of identifier/dot characters, plus each of its
    dot-separated prefixes (so `A.B.C.member` yields A, A.B, A.B.C, ...).  Used
    to decide which auto-discovered modules an entry can reach.  This is a
    deliberate OVER-approximation — a name appearing in a comment or string
    still counts — because the only safe error direction is to KEEP a module
    that turns out unused; wrongly pruning a reachable module would break the
    build. *)
let referenced_name_tokens text =
  let tbl : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  let n = String.length text in
  let is_tok c =
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
    || (c >= '0' && c <= '9') || c = '_' || c = '.'
  in
  let i = ref 0 in
  while !i < n do
    if is_tok text.[!i] then begin
      let start = !i in
      while !i < n && is_tok text.[!i] do incr i done;
      let run = String.sub text start (!i - start) in
      (* Register every dot-prefix of the run so a qualified reference marks
         its enclosing namespace module reachable too. *)
      ignore (List.fold_left (fun acc seg ->
          let path = if acc = "" then seg else acc ^ "." ^ seg in
          Hashtbl.replace tbl path ();
          path) "" (String.split_on_char '.' run))
    end else incr i
  done;
  tbl

(** One reachability seed: the name tokens a source references
    ([referenced_name_tokens]) and the type/constructor names that source
    itself provides ([provided_anchor_names] of its own decls). *)
type ref_seed = {
  seed_tokens : (string, unit) Hashtbl.t;
  seed_own : (string, unit) Hashtbl.t;
  seed_id : int;  (* unique in the process: keys a [session]'s verdict memo *)
}

let seed_counter = ref 0
let make_seed ~tokens ~own =
  incr seed_counter;
  { seed_tokens = tokens; seed_own = own; seed_id = !seed_counter }

let ref_seed ~(own_decls : March_ast.Ast.decl list) text =
  let own = Hashtbl.create 16 in
  List.iter (fun a -> Hashtbl.replace own a ()) (provided_anchor_names own_decls);
  make_seed ~tokens:(referenced_name_tokens text) ~own

(** Does [seed] reach a module named [mod_name] whose type/constructor names
    are [anchors]?  Its module name always counts.  A type or constructor name
    counts only when the seed's source does not define that name itself: a
    bare name a module defines resolves to its own definition (a constructor
    shared with another type resolves to the current module's), so it cannot
    mean another module's same-named type.  Without that exception, every
    discovered module declaring a common type name (`Tally`, `State`, ...)
    was loaded as soon as one module used its own type of that name, and an
    error in any of them failed the build (#1183).  A bare name the source
    uses WITHOUT defining it still reaches every definer, since such a name
    resolves program-wide. *)
let seed_reaches seed ~mod_name ~anchors =
  Hashtbl.mem seed.seed_tokens mod_name
  || List.exists (fun a ->
      Hashtbl.mem seed.seed_tokens a && not (Hashtbl.mem seed.seed_own a))
    anchors

(** Patched texts read in place of files on disk, by real path: the
    [--fix-verify-overlay FILE=TMP] a fix verification child gets when the fix
    it is trying edits a module other than the entry (a callee's signature,
    say).  Empty in every ordinary run. *)
let overlays : (string, string) Hashtbl.t = Hashtbl.create 1

let overlay_key p = try Unix.realpath p with Unix.Unix_error _ -> p

let read_disk path =
  let ic = open_in_bin path in
  let n  = in_channel_length ic in
  let b  = Bytes.create n in
  really_input ic b 0 n;
  close_in ic;
  Bytes.to_string b

let read_file path =
  if Hashtbl.length overlays = 0 then read_disk path
  else match Hashtbl.find_opt overlays (overlay_key path) with
    | Some tmp -> read_disk tmp
    | None -> read_disk path

(** Parse [src] (read from [path]).  Applies a span-remap sidecar when one
    exists (template-lowered files).  On failure returns the parser's message
    and the 1-based line and column it stopped at, so callers can build a
    positioned diagnostic instead of a flat string. *)
let parse_march_file_pos path src =
  match March_parser.Parse.module_ ~filename:path ~stuck:"" src with
  | Ok m ->
    Ok (match March_ast.Span_remap.load_sidecar path with
        | Some tbl -> March_ast.Span_remap.remap_module tbl m
        | None -> m)
  | Error diags ->
    let (d : March_errors.Errors.diagnostic) = List.hd diags in
    let msg =
      if d.message = "" then "parse error"
      else Printf.sprintf "parse error: %s" d.message in
    Error (msg, d.span.March_ast.Ast.start_line,
           d.span.March_ast.Ast.start_col + 1)

(** Parse a .march source file.  Returns [Ok module_ast] or [Error msg]
    with the path and line folded into [msg]. *)
let parse_march_file path src =
  match parse_march_file_pos path src with
  | Ok m -> Ok m
  | Error (msg, line, _col) -> Error (Printf.sprintf "%s:%d: %s" path line msg)

(* Memo of [stdlib_declares_nested], keyed by (stdlib file, dotted path). *)
let stdlib_nested_memo : (string * string, bool) Hashtbl.t = Hashtbl.create 8

(** Does the stdlib file of top-level module [outer] declare the submodule
    path [inner] below it?  [stdlib_declares_nested "Compress" ["Gzip"]] is
    true: compress.march nests `mod Gzip do` in `mod Compress do`.  A nested
    module is no top-level declaration, so [is_stdlib_module] cannot see it;
    the file is parsed (once per process, only for such an import) and its
    nested [DMod]s walked.  A nested `mod A.B` counts as `A` holding `B`. *)
let stdlib_declares_nested (outer : string) (inner : string list) : bool =
  match March_modules.Module_registry.find_stdlib_file outer with
  | None -> false
  | Some file ->
    let key = (file, String.concat "." (outer :: inner)) in
    match Hashtbl.find_opt stdlib_nested_memo key with
    | Some b -> b
    | None ->
      let rec strip_prefix pre l = match pre, l with
        | [], rest -> Some rest
        | p :: pre', x :: l' when p = x -> strip_prefix pre' l'
        | _ -> None
      in
      let rec walk decls segs =
        segs = []
        || List.exists (function
            | March_ast.Ast.DMod (n, _, nested, _) ->
              (match strip_prefix (String.split_on_char '.' n.March_ast.Ast.txt) segs with
               | Some rest -> walk nested rest
               | None -> false)
            | _ -> false) decls
      in
      let b =
        match parse_march_file_pos file (read_file file) with
        | Ok m -> m.March_ast.Ast.mod_name.March_ast.Ast.txt = outer && walk m.March_ast.Ast.mod_decls inner
        | Error _ -> false
        | exception Sys_error _ -> false
      in
      Hashtbl.replace stdlib_nested_memo key b;
      b

(** Recursively collect all .march files under [dir].
    Entries are sorted so discovery order is deterministic — raw
    [Sys.readdir] order is unspecified and filesystem-dependent, which
    would make whole-program module discovery vary across machines.

    A directory named [_build] found on the way down is not entered: it holds
    build output, which includes copies of the project's own sources.  [dir]
    itself may be one, or be inside one (the staged stdlib is
    [_build/default/stdlib]), so only entries are tested, never [dir]. *)
let collect_lib_files dir =
  (* [March_fswalk]: a link back to a directory on the current path
     (`sub -> .`) is not entered again; two in one directory made this walk
     double at every level and `march --check` never returned. *)
  let rec walk ancestors acc d =
    if not (Sys.file_exists d && Sys.is_directory d) then acc
    else
    match March_fswalk.Fswalk.enter ancestors d with
    | None -> acc
    | Some ancestors ->
    begin
      (* A permission-denied directory (e.g. macOS's $TMPDIR/TemporaryItems,
         which [Sys.is_directory] reports as a directory since it stats fine,
         but whose contents are "Operation not permitted") makes [Sys.readdir]
         raise [Sys_error].  Treat any directory we cannot read as empty and
         skip it rather than crashing the whole compile — an unrelated
         unreadable sibling must never abort an otherwise well-typed build. *)
      let entries = try Sys.readdir d with Sys_error _ -> [||] in
      Array.sort compare entries;
      Array.fold_left (fun acc name ->
          (* Skip dotfiles/dotdirs and macOS AppleDouble junk ("._x.march": a
             binary resource-fork file that ends in ".march" but is not source —
             invisible on macOS, a real NUL-leading file on Linux that the lexer
             rejects). Also skips .git/.march/etc. Never a source module. *)
          if String.length name > 0 && name.[0] = '.' then acc
          else
          let p = Filename.concat d name in
          (* A dangling symlink makes [Sys.is_directory] (which stats through
             the link) raise [Sys_error]; skip any entry we can't stat rather
             than aborting the whole compile. *)
          match Sys.is_directory p with
          | true -> if name = "_build" then acc else walk ancestors acc p
          | false -> if Filename.check_suffix p ".march" then p :: acc else acc
          | exception (Sys_error _ | Unix.Unix_error _) -> acc)
        acc entries
    end
  in
  walk March_fswalk.Fswalk.root [] dir

(* ── Per-file cache across [resolve_imports] calls ─────────────────────────

   `march check` (and so `forge build` / `forge check`) calls
   [resolve_imports] once per listed file, and every call reads, parses and
   desugars the WHOLE library search path: on a project with ~600 discovered
   files that was ~1 s per call, 95% of it identical in every call.  The
   cache below keeps, per file, the work that depends on the file alone (its
   parse, its desugar, the `mod` lines [find_file] scans for, its reachability
   tokens and anchors).  Every per-call decision (what is loaded, reached,
   kept, sorted, emitted, which errors are reported) is still made per call,
   so a call's result is the same as with no cache.

   Keys.  An entry is keyed on the path string the file is opened under,
   which is what its spans record (a relative and an absolute spelling of one
   file get separate entries, as they get different spans).  It is used only
   while the file's content digest and the digest of its span-remap sidecar
   ([March_ast.Span_remap.load_sidecar], `<file>.spans`) are unchanged; a new
   version replaces the old entry, so a path holds one entry.  The desugared
   AST is further keyed on [desugar_env_key]: every process-wide input of
   [Desugar.desugar_module] besides the AST (audited 2026-12-02: the
   stdlib-file predicate, the hot-reload migration baselines, protocol
   baselines and expand labels, topology protocols, [emit_runner], the
   migrate-check flag).  Desugar's synthetic span counters are not inputs:
   their numbers must be unique in a process, not equal across desugars.

   Failures.  A parse failure is cached as its (message, line, column) and
   reported again by every call, exactly as before.  What desugaring
   reported is kept with the AST ([d_diags]) and reported by every call that
   loads the file.

   [MARCH_NO_RESOLVER_CACHE=1] gives each call a private table instead, which
   is the uncached behaviour (for equivalence checks and bisecting). *)

type desugared = {
  d_key : Digest.t;
  d_ast : March_ast.Ast.module_;
  d_diags : March_errors.Errors.diagnostic list;  (* what desugaring it reported *)
  d_anchors : string list Lazy.t;  (* [provided_anchor_names] of its decls *)
  d_global : bool Lazy.t;          (* [has_global_effect_decl] of its decls *)
  d_seed : ref_seed Lazy.t;        (* [ref_seed ~own_decls:decls src] *)
}

type parsed =
  | P_error of string * int * int  (* [parse_march_file_pos]'s Error *)
  | P_ok of desugared

type cache_entry = {
  ce_path : string;
  ce_src : string;
  ce_digest : Digest.t;
  ce_sidecar : Digest.t option;
  ce_tokens : (string, unit) Hashtbl.t Lazy.t;  (* [referenced_name_tokens] *)
  ce_mods : (string, unit) Hashtbl.t Lazy.t;    (* see [declared_mod_lines] *)
  mutable ce_parsed : parsed option;
}

let file_cache : (string, cache_entry) Hashtbl.t = Hashtbl.create 256

(** Counters for tests: entries (re)built, and parses (+ desugars) run. *)
let cache_builds = ref 0
let cache_parses = ref 0
(* Library-file reads by path (the read that feeds the cache), for tests. *)
let file_reads : (string, int) Hashtbl.t = Hashtbl.create 64

let clear_cache () = Hashtbl.reset file_cache

let cache_disabled () =
  match Sys.getenv_opt "MARCH_NO_RESOLVER_CACHE" with
  | Some ("" | "0") | None -> false
  | Some _ -> true

(** Every NAME for which [src] has a line starting with `mod NAME` followed
    by a space, tab, CR, LF or the end of the text: exactly the names the old
    per-lookup text scan ([file_declares] in [resolve_imports]) matched. *)
let declared_mod_lines src =
  let tbl = Hashtbl.create 4 in
  let slen = String.length src in
  let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' in
  let rec scan i =
    if i + 4 <= slen then begin
      if (i = 0 || src.[i - 1] = '\n') && String.sub src i 4 = "mod " then begin
        let j = ref (i + 4) in
        while !j < slen && not (is_ws src.[!j]) do incr j done;
        Hashtbl.replace tbl (String.sub src (i + 4) (!j - i - 4)) ()
      end;
      match String.index_from_opt src i '\n' with
      | Some k -> scan (k + 1)
      | None -> ()
    end
  in
  scan 0;
  tbl

(* The digest of [path]'s span-remap sidecar, or [None] when there is none
   (or it cannot be read: [load_sidecar] then applies none either). *)
let sidecar_digest path =
  let sp = path ^ ".spans" in
  if Sys.file_exists sp then
    (try Some (Digest.string (read_file sp)) with _ -> None)
  else None

(** A digest of every process-wide input [Desugar.desugar_module] reads
    besides the module (see the cache comment above).  If one of them ever
    holds a value [Marshal] refuses, every call gets a fresh key, which turns
    desugar caching off rather than risk a stale AST. *)
let desugar_env_counter = ref 0
let desugar_env_key () =
  let module E = March_desugar.Desugar_endpoints in
  let module MD = March_desugar.Desugar_migrate_derive in
  let module S = March_desugar.Desugar_simulation in
  try
    let baselines =
      List.sort compare (Hashtbl.fold (fun k v acc -> (k, v) :: acc) E.baselines []) in
    Digest.string
      (Marshal.to_string
         ( !March_desugar.Desugar_migrate_check.enabled, !E.emit_runner,
           baselines, !E.expand_labels, !E.topology_protocols,
           ( !MD.baseline, !MD.rollback_baseline, !MD.baseline_tys,
             !MD.consented_drops ),
           !S.baseline )
         [ Marshal.No_sharing ])
  with _ ->
    incr desugar_env_counter;
    Digest.string (Printf.sprintf "uncacheable-%d" !desugar_env_counter)

(** [path]'s entry for its current content [src], building a new one (and
    replacing a stale one) when the content or sidecar changed. *)
let cache_entry_for cache path src =
  let digest = Digest.string src in
  let sidecar = sidecar_digest path in
  match Hashtbl.find_opt cache path with
  | Some e when e.ce_digest = digest && e.ce_sidecar = sidecar -> e
  | _ ->
    incr cache_builds;
    let e = { ce_path = path; ce_src = src; ce_digest = digest; ce_sidecar = sidecar;
              ce_tokens = lazy (referenced_name_tokens src);
              ce_mods = lazy (declared_mod_lines src);
              ce_parsed = None } in
    Hashtbl.replace cache path e;
    e

(** The entry's parse, desugared with [~is_entry:false] under [env_key] —
    what the resolver did to every file it loaded. *)
let parsed_of ~env_key e =
  let key =
    Digest.string
      (env_key ^ if !March_desugar.Desugar_actor_names.is_stdlib_file e.ce_path
        then "s" else "u") in
  match e.ce_parsed with
  | Some (P_error _ as p) -> p
  | Some (P_ok d as p) when d.d_key = key -> p
  | _ ->
    incr cache_parses;
    let p =
      match parse_march_file_pos e.ce_path e.ce_src with
      | Error (msg, line, col) -> P_error (msg, line, col)
      | Ok ast ->
        let errors = March_errors.Errors.create () in
        let ast = March_desugar.Desugar.desugar_module ~errors ~is_entry:false ast in
        let decls = ast.March_ast.Ast.mod_decls in
        P_ok { d_key = key; d_ast = ast; d_diags = March_errors.Errors.sorted errors;
               d_anchors = lazy (provided_anchor_names decls);
               d_global = lazy (has_global_effect_decl decls);
               d_seed = lazy (
                 let own = Hashtbl.create 16 in
                 List.iter (fun a -> Hashtbl.replace own a ())
                   (provided_anchor_names decls);
                 make_seed ~tokens:(Lazy.force e.ce_tokens) ~own) }
    in
    e.ce_parsed <- Some p;
    p

(* ── Check sessions: one check's [resolve_imports] calls share their memos ──

   `march check` calls [resolve_imports] once per listed file (116 files on
   forgepm), and every call walks the whole library search path.  The file
   cache above already keeps each file's parse across calls, but each call
   still read and digested every file again, took every file's real path,
   re-ran every [find_file] lookup, and re-ran the reachability fixpoint
   pair by pair: a third of `march check` (plan package A8).

   A [session] holds that work for the calls of one check.  Every memo in it
   is a pure function of the files on disk, which do not change during one
   check, plus the inputs named in its key; every per-call decision (what is
   loaded, reached, kept, sorted, emitted, which errors and notes are
   reported) is still made per call.  So a call with a session returns
   exactly what it returns without one.  A session must not outlive the
   check it was made for: a later edit on disk would not be seen.

   - [s_entries]: path -> its cache entry (read + digest), or the read error.
   - [s_dirs]: library directory -> its [collect_lib_files] listing.
   - [s_real]: path -> [Unix.realpath] (or the path, when that fails).
   - [s_paths]: a search path (or library-path list plus desugar key) -> a
     small number, so the memos below hash an int, not a long list.
   - [s_find], [s_user_provides]: [find_file] and [user_provides], keyed by
     the search path's number and the module name.
   - [s_reach]: per library-path list and desugar key (which fix every
     discovered file's index, module name and anchors), per seed, the
     [seed_reaches] verdict for each file index: '\000' unknown, '\001'
     reaches, '\002' does not. *)
type session = {
  s_cache : (string, cache_entry) Hashtbl.t;
  s_entries : (string, (cache_entry, string) result) Hashtbl.t;
  s_dirs : (string, string list) Hashtbl.t;
  s_real : (string, string) Hashtbl.t;
  s_paths : (string list, int) Hashtbl.t;
  s_find : (int * string, string option) Hashtbl.t;
  s_user_provides : (int * string, bool) Hashtbl.t;
  s_reach : (int, (int, Bytes.t) Hashtbl.t) Hashtbl.t;
}

let session_path_id s key =
  match Hashtbl.find_opt s.s_paths key with
  | Some i -> i
  | None -> let i = Hashtbl.length s.s_paths in Hashtbl.replace s.s_paths key i; i

(** A fresh session.  Under [MARCH_NO_RESOLVER_CACHE] it reads through a
    private file table, as a call without a session does. *)
let new_session () = {
  s_cache = (if cache_disabled () then Hashtbl.create 64 else file_cache);
  s_entries = Hashtbl.create 256;
  s_dirs = Hashtbl.create 8;
  s_real = Hashtbl.create 256;
  s_paths = Hashtbl.create 4;
  s_find = Hashtbl.create 64;
  s_user_provides = Hashtbl.create 16;
  s_reach = Hashtbl.create 1;
}

(* ── Dependency grants: one module name, one side (ocap phase 6, Q2) ──────

   Under a grants file ([March_caps.Dep_grants.active () <> []]) a module name
   must be defined on one side only.  Each granted package is a side; code
   under no granted root (the app and ungranted deps) is one side; the stdlib
   is one side.  Otherwise the resolver's "first file wins" rule would let a
   dependency's module silently replace an app or stdlib module (and run
   ungranted as that code), or the reverse.  Two files on one side keep
   today's behaviour, and with no grants nothing here runs at all, so a
   grant-free build resolves exactly as before. *)

(* The tag in the first field of a resolver error that is a
   [dep_module_conflict] rather than an [import_unresolved]: two definitions
   of one module name, or a granted library root nested in a directory of
   the project's (whose tag carries the manifest position after the colon). *)
let dep_module_conflict_tag = "<dep_module_conflict>"
let dep_root_nested_prefix = "<dep_module_conflict:nested:"

(* The manifest position a nested-root tag carries. *)
let duplicate_test_module_tag = "<duplicate_test_module>"
let stdlib_module_reserved_tag = "<stdlib_module_reserved>"

let nested_tag_at tag =
  let p = String.length dep_root_nested_prefix in
  if String.length tag > p && String.sub tag 0 p = dep_root_nested_prefix then
    Some (String.sub tag p (String.length tag - p - 1))
  else None

(** A loaded file's own desugar errors, which are complete diagnostics, under
    the tag each has in [resolve_imports]'s list. *)
let desugar_errors : (string, March_errors.Errors.diagnostic) Hashtbl.t = Hashtbl.create 8

let desugar_error (d : March_errors.Errors.diagnostic) =
  let sp = d.span in
  let tag = Printf.sprintf "desugar %s:%d:%d %s" sp.March_ast.Ast.file sp.start_line sp.start_col d.code in
  Hashtbl.replace desugar_errors tag d;
  (tag, sp, d.message)

(** The diagnostic code of a [resolve_imports] error. *)
let error_code ((tag, _, _) : string * March_ast.Ast.span * string) : string =
  match Hashtbl.find_opt desugar_errors tag with
  | Some d -> d.code
  | None ->
  if tag = dep_module_conflict_tag || nested_tag_at tag <> None then
    March_errors.Code.dep_module_conflict
  else if tag = stdlib_module_reserved_tag then March_errors.Code.stdlib_module_reserved
  else if tag = duplicate_test_module_tag then March_errors.Code.duplicate_test_module
  else March_errors.Code.import_unresolved

(** The module a [resolve_imports] error says it could not find, if that is
    the error ("Module `M` not found ..."); None for every other error
    (a circular import, an unreadable file, a [dep_module_conflict]). *)
let unresolved_module ((tag, _, msg) : string * March_ast.Ast.span * string)
  : string option =
  let prefix = Printf.sprintf "Module `%s` not found" tag in
  if String.starts_with ~prefix msg then Some tag else None

(** The file itself, relative to the current directory when it is under it:
    `forge test` hands over links to the files it was asked for. *)
let real_display f =
  let real p = try Unix.realpath p with Unix.Unix_error _ -> p in
  let f = real f and cwd = (try real (Sys.getcwd ()) with Sys_error _ -> "") ^ "/" in
  if cwd <> "/" && String.starts_with ~prefix:cwd f
  then String.sub f (String.length cwd) (String.length f - String.length cwd) else f

(** A [resolve_imports] error as a diagnostic, with its code (and, for a
    [dep_module_conflict], the notes and hint that go with it). *)
let diagnostic_of_error ((tag, span, msg) as e) : March_errors.Errors.diagnostic =
  match Hashtbl.find_opt desugar_errors tag with
  | Some d -> d
  | None ->
  let code = error_code e in
  let notes =
    if tag = dep_module_conflict_tag then
      [ "a module belongs to the package whose library root holds its file; \
         with two definitions on different sides the build would keep one and \
         silently drop the other";
        "hint: rename one of the modules, or remove the copy that should not be built" ]
    else if tag = stdlib_module_reserved_tag then
      [ "the prelude, the standard library's own impls and generated code (`derive`, string \
         interpolation) call this module by name, so a program cannot replace it";
        "hint: rename your module" ]
    else if tag = duplicate_test_module_tag then
      [ "a test run loads every test file into one program, and only one module can have the name";
        "hint: rename one of the two modules" ]
    else match nested_tag_at tag with
      | Some at ->
        [ "granted at " ^ at;
          "hint: move the dependency outside the project's directories, or drop its grant" ]
      | None -> [] in
  March_errors.Errors.make ~code ~notes ~span msg

type side = Side_pkg of string | Side_none | Side_stdlib

let describe_side = function
  | Side_pkg p -> Printf.sprintf "package `%s`" p
  | Side_none -> "outside any granted package"
  | Side_stdlib -> "the standard library"

let realpath_or p = try Unix.realpath p with Unix.Unix_error _ -> p

(* [root] holds [p] (real paths). *)
let path_within ~root p =
  p = root
  || (let pre = if root = "/" then "/" else root ^ "/" in
      String.length p > String.length pre
      && String.sub p 0 (String.length pre) = pre)

(** The stdlib directory this process uses, canonical. *)
let stdlib_root () = Option.map realpath_or (March_modules.Module_registry.find_stdlib_dir ())

(** A stdlib file as `stdlib/<path>`, so a message does not depend on where
    the compiler is installed; any other path unchanged. *)
let stdlib_display p =
  let real = realpath_or p in
  match stdlib_root () with
  | Some r when path_within ~root:r real && real <> r ->
    "stdlib/" ^ String.sub real (String.length r + 1) (String.length real - String.length r - 1)
  | _ -> p

(** Whether [p] is a user file: not the stdlib's, nor a file of another copy of
    it (an installed one).  An entry compiled from within stdlib/ must not load
    a stdlib file as user code. *)
let is_user_file p =
  (match stdlib_root () with
   | Some r -> not (path_within ~root:r (realpath_or p))
   | None -> true)
  && not (List.for_all (fun f -> Sys.file_exists (Filename.concat (Filename.dirname p) f))
            [ "prelude.march"; "authority.march"; "list.march" ])

type stdlib_replacement =
  | Unrelated  (** no stdlib module has the name, or the file is a stdlib one *)
  | Replaces of March_errors.Errors.diagnostic
  (** the user module takes the stdlib's place; the warning to show *)
  | Reserved of (string * March_ast.Ast.span * string)
  (** refused ([reserved_stdlib_modules]); a [resolve_imports] error *)

(** What loading the user module [name] from [file] does to the stdlib. *)
let stdlib_replacement (name : March_ast.Ast.name) (file : string) : stdlib_replacement =
  let mn = name.March_ast.Ast.txt in
  match March_modules.Module_registry.find_stdlib_file mn with
  | Some std when is_user_file file ->
    let std = stdlib_display std in
    if List.mem mn reserved_stdlib_modules then
      Reserved
        (stdlib_module_reserved_tag, name.March_ast.Ast.span,
         Printf.sprintf
           "`%s` declares `mod %s`, but the standard library's `%s` (`%s`) cannot be replaced."
           file mn mn std)
    else
      Replaces
        (March_errors.Errors.make ~severity:March_errors.Errors.Warning
           ~code:March_errors.Code.stdlib_module_replaced
           ~notes:[ "hint: rename the module to keep both" ]
           ~span:name.March_ast.Ast.span
           (Printf.sprintf
              "`%s` declares `mod %s`, so `%s` is this module in the whole program and not \
               the standard library's (`%s`)." file mn mn std))
  | _ -> Unrelated

(** [stdlib_decls] without the modules that [decls], a program's loaded user
    modules, replace. *)
let drop_replaced_stdlib ~(decls : March_ast.Ast.decl list) (stdlib_decls : March_ast.Ast.decl list) =
  let names = List.filter_map (function
      | March_ast.Ast.DMod (n, _, _, _) -> Some n.March_ast.Ast.txt | _ -> None) decls in
  List.filter (function
      | March_ast.Ast.DMod (n, _, _, _) -> not (List.mem n.March_ast.Ast.txt names)
      | _ -> true) stdlib_decls

(** Resolve cross-file imports and auto-discover project library files.

    Step 1 resolves explicit [import]/[alias] declarations from the entry
    module (by filename convention).  Step 2 auto-discovers all .march
    files in the library search path so that qualified cross-module calls
    (e.g. MyApp.Router.dispatch) and modules whose declared name does not
    match their filename (mod Bastion.Channel in channel.march) work
    without explicit [use] declarations — required for multi-file projects.

    The search path is [source_dir :: extra_lib_paths @ MARCH_LIB_PATH].
    [extra_lib_paths] lets callers (e.g. the LSP) inject paths derived from
    forge.toml without requiring the env var to be set.

    [strict_parse] makes a phase-1 discovery file that fails to PARSE a
    positioned error instead of a stderr note plus silent drop. The tolerant
    default is deliberate for the LSP, the REPL and ordinary builds (an
    unparsable scratch file on MARCH_LIB_PATH must not fail an unrelated
    entry); a `--test` build sets it, because a sibling test file that is
    dropped shrinks the suite with "0 failures" — the exact failure
    specs/todos/2026-08-17-forge-test-silent-skip-on-compile-failure.md
    describes. Type errors in a kept module were already fatal; this closes
    the parse-error half.

    [tests] is for a test run, where the entry is an ordinary module beside the
    others ([March_driver.Test_program]): it may not have the name of a stdlib
    module that cannot be replaced, and two files that declare one module are an
    error when either has tests, because one of them would not run.  An entry of
    [extra_lib_paths] may be a file.

    [on_warning] gets a [stdlib_module_replaced] warning for every loaded user
    module that takes a stdlib module's place (a caller drops the stdlib copy),
    and the warnings that desugaring a loaded file gave.

    Returns (errors, extra_dmods_to_prepend, user_files) where [user_files]
    is every file loaded as user code (entry + imports + discovered libs) —
    callers use it to decide which typecheck diagnostics are fatal. *)
let resolve_imports ?(extra_lib_paths = []) ?(auto_discover = true)
    ?(strict_parse = false) ?(tests = false) ?session
    ~(on_warning : March_errors.Errors.diagnostic -> unit)
    ~source_file (m : March_ast.Ast.module_) =
  (* Without a session (or with the cache off) the memos live for this call
     only, as they always did. *)
  let session =
    match session with
    | Some s when not (cache_disabled ()) -> s
    | _ -> new_session () in
  let source_dir = Filename.dirname source_file in
  let env_lib_paths =
    match Sys.getenv_opt "MARCH_LIB_PATH" with
    | None -> []
    | Some s -> List.filter (fun d -> d <> "") (String.split_on_char ':' s)
  in
  let all_lib_paths = extra_lib_paths @ env_lib_paths in
  let search_path = source_dir :: all_lib_paths in
  let resolved : (string, March_ast.Ast.decl list) Hashtbl.t = Hashtbl.create 8 in
  (* Track loaded file paths so the same file is never parsed twice *)
  let loaded_paths : (string, unit) Hashtbl.t = Hashtbl.create 8 in
  (* [loaded_paths] is keyed by CANONICAL (realpath) paths for dedup, but
     diagnostic spans carry the path string the file was PARSED under
     (pos_fname = the possibly-relative path used to open it).  Callers do
     exact membership checks of span files against [user_files], so record
     BOTH forms — returning only the canonical form silently un-fixed the
     imported-module error filter (regression fixture:
     test/imports/entry_imports_ill_typed.march). *)
  let user_files = ref [] in
  let note_user_file path canon =
    user_files :=
      path :: (if canon = path then [] else [canon]) @ !user_files
  in
  let in_progress : (string, unit) Hashtbl.t = Hashtbl.create 4 in
  (* Source text of every module reachable via explicit imports (step 1).
     Seeds step-2 reachability analysis so that a qualified reference made
     from an explicitly-imported module (e.g. `use App` then `App.Sub.foo`)
     still keeps [App.Sub] in the build. *)
  let loaded_srcs : ref_seed list ref = ref [] in
  let errors : (string * March_ast.Ast.span * string) list ref = ref [] in
  let dummy_span = March_ast.Ast.dummy_span in
  (* Dependency grants (see [error_code] above): which side each module name
     was first defined on.  Every [claim] is a no-op without grants. *)
  let grants = March_caps.Dep_grants.active () in
  (* Nested grants bind by library root too, so a module name defined both in
     a nested grant's package and elsewhere is the same conflict. *)
  let edges = March_caps.Dep_grants.edges () in
  let grants_on = grants <> [] || edges <> [] in
  let stdlib_root = lazy (stdlib_root ()) in
  let side_of file =
    let real = realpath_or file in
    match Lazy.force stdlib_root with
    | Some r when path_within ~root:r real -> Side_stdlib
    | _ ->
      (match March_caps.Dep_grants.package_of_file file with
       | Some g -> Side_pkg g.March_caps.Dep_grants.g_pkg
       | None ->
         (match March_caps.Dep_grants.owner_of_file file with
          | None -> Side_none
          | Some r ->
            let name =
              List.find_map (fun (e : March_caps.Dep_grants.edge) ->
                  if e.March_caps.Dep_grants.e_root = r then Some e.March_caps.Dep_grants.e_pkg
                  else if e.March_caps.Dep_grants.e_granter_root = r then
                    Some e.March_caps.Dep_grants.e_granter
                  else None)
                edges
            in
            Side_pkg (Option.value ~default:r name)))
  in
  let claims : (string, string * side) Hashtbl.t = Hashtbl.create 16 in
  let claim (name : March_ast.Ast.name) file =
    if grants_on then begin
      let mn = name.March_ast.Ast.txt in
      let side = side_of file in
      if not (Hashtbl.mem claims mn) then
        (match March_modules.Module_registry.find_stdlib_file mn with
         | Some p -> Hashtbl.add claims mn (stdlib_display p, Side_stdlib)
         | None -> ());
      match Hashtbl.find_opt claims mn with
      | None -> Hashtbl.add claims mn (file, side)
      | Some (f0, s0) ->
        if s0 <> side && realpath_or f0 <> realpath_or file then
          errors := (dep_module_conflict_tag, name.March_ast.Ast.span,
                     Printf.sprintf
                       "Module `%s` is defined twice under dependency grants: in `%s` (%s) \
                        and in `%s` (%s)."
                       mn f0 (describe_side s0) file (describe_side side)) :: !errors
    end
  in
  let may_replace_stdlib name file =
    (* Under grants the stdlib is a side of its own: [claim] refuses. *)
    if grants_on then true
    else match stdlib_replacement name file with
    | Unrelated -> true
    | Replaces d -> on_warning d; true
    | Reserved e -> errors := e :: !errors; false
  in
  (* What desugaring a loaded file reported: its errors fail the build, as the
     entry file's do. *)
  let report_desugar (d : desugared) =
    List.iter (fun (diag : March_errors.Errors.diagnostic) ->
        if diag.severity = March_errors.Errors.Error
        then errors := desugar_error diag :: !errors
        else on_warning diag) d.d_diags in
  (* Pre-mark the entry file so auto-discovery never re-loads it.
     Canonicalise the path so that relative and absolute references to the
     same file are treated as identical (prevents the file being loaded a
     second time when it also appears in the lib path as an absolute path). *)
  let canonical_source =
    (try Unix.realpath source_file with Unix.Unix_error _ -> source_file) in
  Hashtbl.add loaded_paths canonical_source ();
  note_user_file source_file canonical_source;
  claim m.March_ast.Ast.mod_name source_file;
  if tests && not grants_on then
    (match stdlib_replacement m.March_ast.Ast.mod_name source_file with
     | Reserved e -> errors := e :: !errors
     | Unrelated | Replaces _ -> ());
  (* Which file declares each module, and whether it has tests ([tests]). *)
  let test_modules : (string, string * bool) Hashtbl.t = Hashtbl.create 16 in
  let one_test_module (ast : March_ast.Ast.module_) file =
    if tests then begin
      let name = ast.March_ast.Ast.mod_name and real f = realpath_or f in
      let has_tests = List.exists (function
          | March_ast.Ast.DTest _ | March_ast.Ast.DDescribe _ -> true
          | _ -> false) ast.March_ast.Ast.mod_decls in
      match Hashtbl.find_opt test_modules name.March_ast.Ast.txt with
      | Some (first, first_tests) ->
        if (has_tests || first_tests) && real first <> real file then
          errors := (duplicate_test_module_tag, name.March_ast.Ast.span,
                     Printf.sprintf "Two files declare `mod %s`: `%s` and `%s`."
                       name.March_ast.Ast.txt (real_display first) (real_display file)) :: !errors
      | None -> Hashtbl.replace test_modules name.March_ast.Ast.txt (file, has_tests)
    end in
  one_test_module m source_file;
  (* A granted library root inside the entry's source directory, or strictly
     inside a library directory that belongs to no granted package (the
     project's own lib/), would have its files discovered as the project's
     own code too: refuse it. *)
  if grants_on then begin
    let src_real = realpath_or source_dir in
    (* A real path under the current directory is shown relative to it. *)
    let cwd = lazy (try Some (realpath_or (Sys.getcwd ())) with Sys_error _ -> None) in
    let display_path p =
      match Lazy.force cwd with
      | Some c when p <> c && path_within ~root:c p ->
        let pre = if c = "/" then 1 else String.length c + 1 in
        String.sub p pre (String.length p - pre)
      | _ -> p in
    let in_some_root d =
      List.exists (fun (g : March_caps.Dep_grants.grant) ->
          path_within ~root:g.March_caps.Dep_grants.g_root d) grants in
    List.iter (fun (g : March_caps.Dep_grants.grant) ->
        let open March_caps.Dep_grants in
        (* The manifest line when the manifest can be shown, else the entry
           module (the note names the manifest position either way). *)
        let span =
          if Sys.file_exists g.g_manifest then
            { March_ast.Ast.file = g.g_manifest; start_line = g.g_line; start_col = 0;
              end_line = g.g_line; end_col = 0 }
          else m.March_ast.Ast.mod_name.March_ast.Ast.span in
        let tag = Printf.sprintf "%s%s:%d>" dep_root_nested_prefix g.g_manifest g.g_line in
        let nested dir what =
          errors := (tag, span,
                     Printf.sprintf
                       "The library root `%s` of package `%s` lies inside %s `%s`, so its \
                        modules would also be built as code outside the package."
                       (display_path g.g_root) g.g_pkg what dir) :: !errors in
        if path_within ~root:src_real g.g_root then
          nested (display_path src_real) "the entry's source directory"
        else
          match
            List.find_opt (fun d ->
                d <> g.g_root && path_within ~root:d g.g_root && not (in_some_root d))
              (List.map realpath_or all_lib_paths)
          with
          | Some d -> nested (display_path d) "the library directory"
          | None -> ())
      grants
  end;

  (* The file cache (see [file_cache]), and the session's reads: each file is
     read, and each directory walked, at most once per session.  Not across
     sessions, so a changed or added file is always seen by the next one. *)
  let cache = session.s_cache in
  let env_key = desugar_env_key () in
  let read_memo = session.s_entries in
  let realpath p =
    match Hashtbl.find_opt session.s_real p with
    | Some r -> r
    | None ->
      let r = try Unix.realpath p with Unix.Unix_error _ -> p in
      Hashtbl.replace session.s_real p r; r
  in
  let entry_of path =
    match Hashtbl.find_opt read_memo path with
    | Some r -> r
    | None ->
      let r =
        Hashtbl.replace file_reads path
          (1 + Option.value ~default:0 (Hashtbl.find_opt file_reads path));
        match read_file path with
        | src -> Ok (cache_entry_for cache path src)
        | exception Sys_error msg -> Error msg in
      Hashtbl.replace read_memo path r;
      r
  in
  let dir_memo = session.s_dirs in
  let lib_files dir =
    match Hashtbl.find_opt dir_memo dir with
    | Some fs -> fs
    | None ->
      let fs =
        if Filename.check_suffix dir ".march" && Sys.file_exists dir && not (Sys.is_directory dir)
        then [ dir ] else collect_lib_files dir in
      Hashtbl.replace dir_memo dir fs; fs
  in
  (* Does [path] declare `mod [mod_name]` at the start of a line?  A cheap
     textual check — enough to locate the file, which is then parsed
     properly by [load]. *)
  let file_declares path mod_name =
    match entry_of path with
    | Error _ -> false
    | Ok e -> Hashtbl.mem (Lazy.force e.ce_mods) mod_name
  in

  (* The conventional dotted->path mapping first ("MyApp.Router" ->
     "my_app/router.march"), then a scan for the file that actually DECLARES
     the module.  The scan matters because a module's file need not follow
     the convention: step 2's auto-discovery keys off the `mod` declaration,
     not the path, so such a module was always reachable — just not by
     explicit `import`.  depot declares `mod Depot.Query` in
     lib/api/depot_query.march, and until [import_refs] began yielding
     dotted candidates that import resolved only because "Depot" sat
     (wrongly) in the stdlib name list and suppressed the lookup entirely.
     Scanning only on a miss keeps the common path a single [Sys.file_exists]
     and preserves the precise "looked for <path>" diagnostic for a module
     that genuinely is not there. *)
  let find_file_uncached mod_name =
    let fname = module_name_to_filename mod_name in
    (* For a stdlib name, only a file that declares the module is the user's
       ([user_provides]); for any other, a file that does not is reported. *)
    let stdlib_name = is_stdlib_module mod_name in
    match
      List.find_map (fun dir ->
          let p = Filename.concat dir fname in
          if Sys.file_exists p && (not stdlib_name || file_declares p mod_name)
          then Some p else None
        ) search_path
    with
    | Some p -> Some p
    | None ->
      List.find_map (fun dir ->
          List.find_opt (fun p -> file_declares p mod_name)
            (lib_files dir)
        ) search_path
  in
  let search_path_id = session_path_id session search_path in
  let find_file mod_name =
    let k = (search_path_id, mod_name) in
    match Hashtbl.find_opt session.s_find k with
    | Some r -> r
    | None -> let r = find_file_uncached mod_name in Hashtbl.replace session.s_find k r; r
  in
  (* Does the user's own code provide [mod_name], although the stdlib also
     declares it?  Searched where an import of a non-stdlib name is searched
     ([find_file]): the conventional path in each search directory, then the
     file in each search directory's tree that declares the module.  The
     file must really declare the module, and a file inside the stdlib
     directory never counts (an entry compiled from within stdlib/ must not
     load a stdlib file a second time as user code).  So a user module that
     shares a newly recognised stdlib module's name (`Parser`, `Node`,
     `Task`, …) loads from the user's file wherever it was found before; it
     never silently binds to the stdlib module instead.
     For [legacy_stdlib_module_names] (see there) only the conventional path
     counts. *)
  let user_provides_memo = session.s_user_provides in
  let user_provides mod_name =
    let mod_name_key = (search_path_id, mod_name) in
    match Hashtbl.find_opt user_provides_memo mod_name_key with
    | Some b -> b
    | None ->
    let user_declares p = is_user_file p && file_declares p mod_name in
    let fname = module_name_to_filename mod_name in
    let b =
      List.exists (fun dir ->
          let p = Filename.concat dir fname in
          Sys.file_exists p && user_declares p) search_path
      || (not (List.mem mod_name legacy_stdlib_module_names)
          && List.exists (fun dir -> List.exists user_declares (lib_files dir))
               search_path)
    in
    Hashtbl.replace user_provides_memo mod_name_key b;
    b
  in

  let rec load mod_name ~from_span =
    if Hashtbl.mem resolved mod_name then
      (* Already emitted at some point — never re-emit (would duplicate decls) *)
      []
    else if Hashtbl.mem in_progress mod_name then begin
      errors := (mod_name, from_span,
        Printf.sprintf
          "Circular import: module `%s` imports itself (directly or transitively)."
          mod_name) :: !errors;
      []
    end else begin
      Hashtbl.add in_progress mod_name ();
      let result =
        match find_file mod_name with
        | None ->
          if not (is_stdlib_module mod_name) then
            errors := (mod_name, from_span,
              Printf.sprintf
                "Module `%s` not found (looked for `%s` in the source directory)."
                mod_name (module_name_to_filename mod_name)) :: !errors;
          []
        | Some file_path ->
          let canon_fp = realpath file_path in
          if Hashtbl.mem loaded_paths canon_fp then
            (* Already loaded (entry file or earlier import) — avoid duplication *)
            []
          else begin
            Hashtbl.add loaded_paths canon_fp ();
            note_user_file file_path canon_fp;
            let entry =
              match entry_of file_path with
              | Ok e -> Some e
              | Error msg ->
                errors := (mod_name, from_span,
                  Printf.sprintf "Cannot read `%s`: %s." file_path msg) :: !errors;
                None
            in
            match entry with
            | None -> []
            | Some e when e.ce_src = "" -> []
            | Some e ->
              match parsed_of ~env_key e with
              | P_error (msg, line, _col) ->
                (* [parse_march_file]'s message: path and line folded in. *)
                loaded_srcs :=
                  make_seed ~tokens:(Lazy.force e.ce_tokens) ~own:(Hashtbl.create 1)
                  :: !loaded_srcs;
                errors := (mod_name, from_span,
                           Printf.sprintf "%s:%d: %s" file_path line msg) :: !errors; []
              | P_ok d when not (may_replace_stdlib d.d_ast.March_ast.Ast.mod_name file_path) ->
                []
              | P_ok d ->
                let ast = d.d_ast in
                report_desugar d;
                one_test_module ast file_path;
                claim ast.March_ast.Ast.mod_name file_path;
                loaded_srcs := Lazy.force d.d_seed :: !loaded_srcs;
                (* Mark resolved BEFORE recursing so cycles don't duplicate. *)
                Hashtbl.add resolved mod_name [];
                let transitive = load_refs ast.March_ast.Ast.mod_decls in
                let self_dmod =
                  March_ast.Ast.DMod (ast.March_ast.Ast.mod_name,
                                      March_ast.Ast.Public,
                                      ast.March_ast.Ast.mod_decls,
                                      dummy_span)
                in
                (* Emit transitive imports as top-level siblings, NOT nested.
                   Nesting would cause TIR to prefix their fn names with this
                   module's name (e.g. `Runner.foo` → `Processes.Runner.foo`),
                   which breaks qualified cross-module calls at link time. *)
                transitive @ [self_dmod]
          end
      in
      Hashtbl.remove in_progress mod_name;
      result
    end

  and load_refs decls =
    let refs = import_refs decls in
    let seen : (string, unit) Hashtbl.t = Hashtbl.create 4 in
    List.concat_map (fun (candidates, span) ->
        (* A candidate that names a stdlib module is served by the stdlib
           (deferred to stdlib loading, never routed through this file
           resolver) unless the user's own code provides a module of that
           name ([user_provides]).  The rest are looked up as files, longest
           (most specific) first — see [import_refs]'s doc comment for why a
           dotted path is ambiguous between a same-named top-level file and
           a nested submodule — and the first with a REAL file wins, even
           when the whole path is a stdlib module: a user `js.march` with
           `mod Js do mod Dom` serves `use Js.Dom`.  With no user file, a
           whole path that is a stdlib module (`use Js.Dom`, `use
           Actor.Theory`) is done (`Js` is no module at all).  So is a path
           whose longest stdlib-module prefix's file nests the rest as
           submodules (`use Compress.Gzip`, `use CRDT.GCounter.*`: compress.march
           declares `mod Compress do mod Gzip do`).  Otherwise fall through to
           the longest remaining candidate so the "not found" diagnostic names
           the path that was written. *)
        let served_by_stdlib c = is_stdlib_module c && not (user_provides c) in
        let filtered = List.filter (fun c -> not (served_by_stdlib c)) candidates in
        let nested_in_stdlib full =
          (* The longest strict prefix that is a stdlib module decides: a
             user-provided one is not the stdlib's, and its file was already
             tried above. *)
          let segs = String.split_on_char '.' full in
          match List.find_opt is_stdlib_module (List.tl candidates) with
          | Some outer when served_by_stdlib outer ->
            let n = List.length (String.split_on_char '.' outer) in
            stdlib_declares_nested outer (List.filteri (fun i _ -> i >= n) segs)
          | _ -> false
        in
        let target =
          match List.find_opt (fun c -> find_file c <> None) filtered with
          | Some c -> Some c
          | None ->
            (match candidates, filtered with
             | full :: _, _ when served_by_stdlib full -> None
             | full :: _ :: _, _ when nested_in_stdlib full -> None
             | _, [] -> None
             | _, c :: _ -> Some c)
        in
        match target with
        | None -> []
        | Some target ->
          if Hashtbl.mem seen target then []
          else begin
            Hashtbl.add seen target ();
            load target ~from_span:span
          end
      ) refs
  in

  (* Step 1: resolve explicit imports (DUse/DAlias) from the entry file *)
  let explicit_decls = load_refs m.March_ast.Ast.mod_decls in
  (* Mark all explicitly-loaded modules (and their nested transitive deps) as
     already-emitted.  This prevents them from being re-embedded as transitive
     deps inside auto-discovered DMods in step 2.  Without this, every
     submodule that does `import App` would embed the entire App DMod
     inside itself, causing O(N²) typecheck cost. *)
  let rec mark_emitted_decls = function
    | [] -> ()
    | March_ast.Ast.DMod ({March_ast.Ast.txt = mn; _}, _, inner, _) :: rest ->
      Hashtbl.replace resolved mn [];
      mark_emitted_decls inner;
      mark_emitted_decls rest
    | _ :: rest -> mark_emitted_decls rest
  in
  mark_emitted_decls explicit_decls;

  (* Step 2: auto-discover all .march files in the library search path.
     Load any that were not already pulled in via explicit imports.
     Two-phase: parse all files first to learn their module names, then sort
     by module-name depth (more dot-segments = deeper namespace = fewer
     dependents = load first) so dependencies are in env before their users. *)
  let dot_count s =
    String.fold_left (fun n c -> if c = '.' then n + 1 else n) 0 s
  in
  (* Entry source text — the primary reachability seed.  If it cannot be read,
     pruning is disabled (fall back to loading every discovered module) so a
     read failure never silently drops a module the entry needs. *)
  let entry_src = try Some (read_file source_file) with Sys_error _ -> None in
  let auto_decls =
    if not auto_discover then []
    else begin
      (* Phase 1: parse + desugar every un-loaded discovered file across ALL
         lib dirs, keeping its source text for reachability analysis. *)
      (* [flat_idx] numbers every file of every library directory in search
         order, whatever becomes of it, so a number names the same file in
         every call of a session (the key of [s_reach]). *)
      let flat_n = ref 0 in
      let all_parsed =
        List.concat_map (fun (dir_idx, lib_dir) ->
            let files = lib_files lib_dir in
            List.filter_map (fun file_path ->
                let flat_idx = !flat_n in
                incr flat_n;
                let canon_fp = realpath file_path in
                if Hashtbl.mem loaded_paths canon_fp then None
                else
                  match entry_of file_path with
                  | Error _ -> None
                  | Ok e when e.ce_src = "" -> None
                  | Ok e ->
                    match parsed_of ~env_key e with
                    | P_error (msg, line, col) when strict_parse ->
                      let span = { March_ast.Ast.file = file_path;
                                   start_line = line; start_col = col;
                                   end_line = line; end_col = col } in
                      errors := ("<discovered>", span,
                                 msg ^ " (in a file discovered on MARCH_LIB_PATH; "
                                 ^ "a --test build refuses to drop an unparsable "
                                 ^ "test module and silently run fewer tests)")
                                :: !errors;
                      None
                    | P_error (msg, line, _col) ->
                      Printf.eprintf "[lib] %s:%d: %s\n%!" file_path line msg; None
                    | P_ok d ->
                      Some ((dir_idx, flat_idx), canon_fp, file_path, d.d_ast, d)
              ) files
          ) (List.mapi (fun i d -> (i, d)) all_lib_paths)
      in
      (* Reachability pruning.  An auto-discovered library module is only
         built when the entry can actually reach it — directly or transitively,
         by textually referencing its module name — OR when it carries a
         global-effect decl (a typeclass instance, protocol, FFI block, ...)
         that may be used without naming the module.  This keeps one broken,
         UNRELATED library module from failing an entry that never references
         it, while still preventing that module's ill-typed TIR from reaching
         codegen: it is dropped from the program entirely, not merely tolerated
         (the failure mode of the earlier "load everything" design).  A module
         the entry DOES reference stays in the build and still errors.

         References are over-approximated (see [referenced_name_tokens]): the
         only safe error is to KEEP a module, never to wrongly prune one. *)
      let mod_name_of ast = ast.March_ast.Ast.mod_name.March_ast.Ast.txt in
      (* Pruning keys off being able to read the entry source (the primary
         reachability seed).  When it cannot be read — e.g. the REPL/LSP passing
         a synthetic path — fall back to the historical "load everything"
         behavior rather than risk dropping a module the entry needs. *)
      let pruning_enabled = entry_src <> None in
      let reachable : (string, unit) Hashtbl.t = Hashtbl.create 64 in
      if pruning_enabled then begin
        (* For each discovered module: its declared name, the type/ctor names
           that also keep it (see [seed_reaches]), and the seed of its own
           source (transitive spread). *)
        let discovered =
          List.map (fun ((_, flat_idx), _, _, ast, d) ->
              (flat_idx, mod_name_of ast, Lazy.force d.d_anchors, Lazy.force d.d_seed))
            all_parsed
        in
        (* The session's verdicts for this search path and desugar key.  A
           verdict is [seed_reaches] of a seed and a file, both fixed for the
           session, so it is computed at most once per session. *)
        let verdicts_by_seed =
          (* The desugar key is a digest: as a list element it cannot be
             mistaken for a directory. *)
          let k = session_path_id session (env_key :: all_lib_paths) in
          match Hashtbl.find_opt session.s_reach k with
          | Some t -> t
          | None -> let t = Hashtbl.create 256 in Hashtbl.replace session.s_reach k t; t
        in
        let verdicts seed =
          match Hashtbl.find_opt verdicts_by_seed seed.seed_id with
          | Some b when Bytes.length b = !flat_n -> b
          | _ ->
            let b = Bytes.make !flat_n '\000' in
            Hashtbl.replace verdicts_by_seed seed.seed_id b; b
        in
        let queue : ref_seed Queue.t = Queue.create () in
        (* A module kept UNCONDITIONALLY below (via [has_global_effect_decl] —
           e.g. a sibling test file with its own `describe` blocks, which is
           never the compile entry but is still emitted) must also have its
           OWN references seeded into reachability.  Without this, a library
           module referenced only from such a sibling — never from the entry
           file itself or its explicit imports — is wrongly pruned: `forge
           test` picks one test file as the compile entry (alphabetically
           first) and relies on auto-discovery for the rest, so a lib module
           used only by a non-entry test file has no seed that ever reaches
           it, and disappears from the program with a misleading "Unknown
           module" error at typecheck time instead of a pruning diagnostic. *)
        let unconditional_seeds =
          List.filter_map (fun (_, _, _, _, d) ->
              if Lazy.force d.d_global then Some (Lazy.force d.d_seed) else None)
            all_parsed
        in
        let seeds =
          (match entry_src with
           | Some s -> [ref_seed ~own_decls:m.March_ast.Ast.mod_decls s]
           | None -> [])
          @ !loaded_srcs @ unconditional_seeds in
        List.iter (fun seed -> Queue.add seed queue) seeds;
        while not (Queue.is_empty queue) do
          let seed = Queue.take queue in
          let v = verdicts seed in
          let reaches flat_idx mn anchors =
            match Bytes.get v flat_idx with
            | '\001' -> true
            | '\002' -> false
            | _ ->
              let r = seed_reaches seed ~mod_name:mn ~anchors in
              Bytes.set v flat_idx (if r then '\001' else '\002');
              r
          in
          List.iter (fun (flat_idx, mn, anchors, own_seed) ->
              (* Both tests are pure, so the cheap verdict goes first. *)
              if reaches flat_idx mn anchors
                 && not (Hashtbl.mem reachable mn) then begin
                Hashtbl.add reachable mn ();
                Queue.add own_seed queue
              end)
            discovered
        done
      end;
      let keep ast d =
        not pruning_enabled
        || Hashtbl.mem reachable (mod_name_of ast)
        || Lazy.force d.d_global
      in
      (* Sort: SEARCH-PATH ORDER first, then more dot-segments in mod name
         (namespace leaves), then alphabetically for determinism.

         The search-path key is what keeps the caller's ordering intent
         intact.  `forge test` places lib/ before test/ on MARCH_LIB_PATH
         precisely because test modules call into lib modules and never the
         reverse: a lib function still bound to its pass-1 Mono placeholder,
         pinned first by a TEST call site, makes every later call site with
         a different record shape fail to unify.  Sorting on the module name
         alone silently undid that — `Forgepm.Test.*` and `Forgepm.Web.*`
         have equal dot-counts, so "Test" sorted ahead of "Web" and the test
         modules were checked first, yielding a wall of `expected () but got
         Unit`.  Within one directory the dot-count rule still applies. *)
      let sorted = List.sort (fun ((ia, _), _, _, a, _) ((ib, _), _, _, b, _) ->
          if ia <> ib then compare ia ib
          else
            let da = dot_count (mod_name_of a) and db = dot_count (mod_name_of b) in
            if db <> da then compare db da
            else compare (mod_name_of a) (mod_name_of b)
        ) all_parsed in
      (* Phase 2: build DMods in sorted order for KEPT modules only.  Emit
         transitive imports as top-level siblings (not nested) to avoid
         name-mangling collisions.  [canon_fp] keys the dedup; [orig_path] is
         the string the file was parsed under (= what its spans carry),
         recorded for user_files.  A pruned module is skipped entirely — never
         noted as a user file, never emitted, never typechecked. *)
      List.concat_map (fun (_dir_idx, canon_fp, orig_path, ast, d) ->
          if Hashtbl.mem loaded_paths canon_fp then []
          else if not (keep ast d) then []
          else if not (may_replace_stdlib ast.March_ast.Ast.mod_name orig_path) then begin
            Hashtbl.add loaded_paths canon_fp ();
            note_user_file orig_path canon_fp;
            []
          end
          else begin
            Hashtbl.add loaded_paths canon_fp ();
            note_user_file orig_path canon_fp;
            report_desugar d;
            one_test_module ast orig_path;
            claim ast.March_ast.Ast.mod_name orig_path;
            let mn = mod_name_of ast in
            if Hashtbl.mem resolved mn then []
            else begin
              (* Mark emitted BEFORE load_refs so recursive imports don't
                 re-emit this module inside their own transitive set. *)
              Hashtbl.add resolved mn [];
              let transitive = load_refs ast.March_ast.Ast.mod_decls in
              let self_dmod =
                March_ast.Ast.DMod (ast.March_ast.Ast.mod_name,
                                    March_ast.Ast.Public,
                                    ast.March_ast.Ast.mod_decls,
                                    dummy_span)
              in
              transitive @ [self_dmod]
            end
          end
        ) sorted
    end
  in

  (* Every file loaded here is USER code (the entry file plus modules from
     the source dir / lib path).  Callers use this list to decide which
     typecheck diagnostics are fatal: errors in any of these files must
     abort, while stdlib-internal errors are tolerated (some stdlib modules
     are WIP).  Membership is exact, so [user_files] carries BOTH the
     parse-time path string of each file (what its spans record) and its
     canonical realpath — and is robust against stdlib files whose cached
     spans point at a different install location. *)
  (!errors, explicit_decls @ auto_decls,
   List.sort_uniq String.compare !user_files)
