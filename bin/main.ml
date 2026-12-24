(** March compiler entry point. *)

open Toolchain
open Flags

(* Major-GC pacing: [space_overhead] 200 instead of OCaml 5's 120.  Measured
   on topology, test_dataframe, depot's `march check` and forgepm's check
   (interleaved, median of 3): 3-4% less wall time, 4-26% more peak RSS; a
   larger minor heap was slower.  OCAMLRUNPARAM's own `o=` still wins, so
   the old pacing is one `OCAMLRUNPARAM=o=120` away. *)
let () =
  let sets_o =
    match Sys.getenv_opt "OCAMLRUNPARAM" with
    | None -> false
    | Some s ->
      List.exists (fun kv -> String.length kv >= 2 && kv.[0] = 'o' && kv.[1] = '=')
        (String.split_on_char ',' s)
  in
  if not sets_o then Gc.set { (Gc.get ()) with Gc.space_overhead = 200 }

(* ── JS output bundling ─────────────────────────────────────────────

   [march --target js -o out/x.mjs] leaves out/ runnable: every module the
   output imports by a relative path is copied there at that path, then every
   relative module those import, transitively.  A top-level [march_*.mjs] is
   the runtime's own file; any other module is found next to the module that
   imports it or — for the output's own imports, which come from externs
   anywhere in the program — under the entry file's directory or a
   MARCH_LIB_PATH root, searched for a directory holding that relative path.
   march_runtime.mjs and march_dom.mjs are always copied, as before. *)

let js_relative_imports (text : string) : string list =
  let n = String.length text in
  let found = ref [] in
  let take i =
    (* [i] is just past an opening quote: the specifier runs to the next one *)
    match String.index_from_opt text i '"' with
    | Some j ->
      let spec = String.sub text i (j - i) in
      let starts p = String.length spec > String.length p
                     && String.sub spec 0 (String.length p) = p in
      if starts "./" || starts "../" then found := spec :: !found
    | None -> ()
  in
  List.iter (fun key ->
    let kl = String.length key in
    let i = ref 0 in
    while !i + kl <= n do
      if String.sub text !i kl = key then (take (!i + kl); i := !i + kl)
      else incr i
    done) [ "from \""; "import \"" ];
  List.sort_uniq String.compare !found

(* A relative path with "." and ".." resolved; None if it climbs out. *)
let normalize_rel_path (p : string) : string option =
  let rec go acc = function
    | [] -> Some (List.rev acc)
    | ("." | "") :: rest -> go acc rest
    | ".." :: rest -> (match acc with _ :: a -> go a rest | [] -> None)
    | x :: rest -> go (x :: acc) rest
  in
  Option.map (String.concat "/") (go [] (String.split_on_char '/' p))

(* Every directory under [dir] (to [depth]) holding [rel], in sorted order. *)
let find_all_under ~(depth : int) (dir : string) (rel : string) : string list =
  let rec go ancestors ~depth dir =
    match March_fswalk.Fswalk.enter ancestors dir with
    | None -> []
    | Some ancestors ->
    let here = Filename.concat dir rel in
    let found = if Sys.file_exists here then [ here ] else [] in
    if depth = 0 then found
    else
      let entries = try Array.to_list (Sys.readdir dir) with Sys_error _ -> [] in
      found @ List.concat_map (fun d ->
          let path = Filename.concat dir d in
          if d <> "" && d.[0] <> '.' && d <> "_build" && d <> "node_modules"
             && (try Sys.is_directory path with Sys_error _ -> false)
          then go ancestors ~depth:(depth - 1) path else [])
        (List.sort String.compare entries)
  in
  go March_fswalk.Fswalk.root ~depth dir

let read_whole_file (path : string) : string =
  let ic = open_in_bin path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic; s

(* An output path that cannot be written is the user's filesystem, not a
   compiler bug: a plain error naming the path, exit 1 (issue #1181; it used
   to reach the catch-all handler and print an internal compiler error). *)
let output_path_error (path : string) (reason : string) : 'a =
  Printf.eprintf "march: error: cannot write the output %s: %s\n%!" path reason;
  exit 1

(* Make [path] writable as a build output: create its missing parent
   directories (`-o dist/app.mjs` with no `dist/` yet), and reject up front a
   path that is a directory or sits under a non-directory. *)
let prepare_output_path (path : string) : unit =
  if Sys.file_exists path && Sys.is_directory path then
    output_path_error path "it is a directory";
  let dir = Filename.dirname path in
  (try mkdir_p dir with
   | Unix.Unix_error (e, _, _) ->
     output_path_error path
       (Printf.sprintf "cannot create the directory %s (%s)" dir (Unix.error_message e))
   | Sys_error msg -> output_path_error path msg);
  if not (Sys.file_exists dir && Sys.is_directory dir) then
    output_path_error path (dir ^ " is not a directory")

(* Write [contents] to the output [path], reporting a failure as
   [output_path_error] rather than letting [Sys_error] escape. *)
let write_output_file (path : string) (contents : string) : unit =
  try
    let oc = open_out_bin path in
    Fun.protect ~finally:(fun () -> close_out_noerr oc)
      (fun () -> output_string oc contents; close_out oc)
  with Sys_error msg -> output_path_error path msg

let bundle_js_modules ~(src_file : string) ~(out_bin : string) : unit =
  let out_dir = Filename.dirname out_bin in
  let roots =
    Filename.dirname src_file
    :: (match Sys.getenv_opt "MARCH_LIB_PATH" with
        | Some p -> List.filter (fun d -> d <> "") (String.split_on_char ':' p)
        | None -> []) in
  let copied = Hashtbl.create 8 in
  let rec mkdirs d =
    if d <> "." && d <> "/" && d <> "" && not (Sys.file_exists d) then begin
      mkdirs (Filename.dirname d);
      (try Sys.mkdir d 0o755 with Sys_error _ -> ())
    end in
  (* [rel]: the module's path under out_dir.  [beside]: where its importer's
     source sits, to look for it there first (None for the output's imports). *)
  let rec copy_module ~(beside : string option) (rel : string) =
    if not (Hashtbl.mem copied rel) then begin
      Hashtbl.replace copied rel ();
      let base = Filename.basename rel in
      let runtime =
        if Filename.dirname rel = "." && String.length base > 6
           && String.sub base 0 6 = "march_"
        then find_runtime_file base else None in
      let src = match runtime, beside with
        | Some _, _ -> runtime
        | None, Some p when Sys.file_exists p -> Some p
        | None, _ ->
          (* Two different files at that relative path would make the pick
             arbitrary: refuse rather than bundle the wrong module. *)
          let all = List.concat_map (fun root -> find_all_under ~depth:6 root rel) roots in
          let distinct =
            List.fold_left (fun acc f ->
              if List.exists (fun g -> read_whole_file g = read_whole_file f) acc
              then acc else acc @ [ f ]) [] all in
          (match distinct with
           | [] -> None
           | [ f ] -> Some f
           | fs ->
             Printf.eprintf "march: error: the JS output imports ./%s, which matches more than one file:\n%s\n\
                             Give the extern module a path unique under the entry's directory and MARCH_LIB_PATH.\n"
               rel (String.concat "\n" (List.map (fun f -> "  " ^ f) fs));
             exit 1)
      in
      match src with
      | None ->
        Printf.eprintf "march: warning: cannot find %s (imported by the JS output)\n" rel
      | Some src ->
        let dest = Filename.concat out_dir rel in
        mkdirs (Filename.dirname dest);
        let content = read_whole_file src in
        if not (Sys.file_exists dest && read_whole_file dest = content) then begin
          let oc = open_out_bin dest in
          output_string oc content; close_out oc
        end;
        List.iter (fun spec ->
          match normalize_rel_path (Filename.dirname rel ^ "/" ^ spec) with
          | Some r ->
            copy_module
              ~beside:(Some (Filename.concat (Filename.dirname src) spec)) r
          | None ->
            Printf.eprintf
              "march: warning: %s imports %s, outside the output directory\n" rel spec)
          (js_relative_imports content)
    end
  in
  copy_module ~beside:None "march_runtime.mjs";
  copy_module ~beside:None "march_dom.mjs";
  List.iter (fun spec ->
    match normalize_rel_path spec with
    | Some r -> copy_module ~beside:None r
    | None ->
      Printf.eprintf "march: warning: the JS output imports %s, outside its directory\n" spec)
    (js_relative_imports (read_whole_file out_bin))


(** The file tag of every span inside code the desugarer GENERATES — a
    `derive` expansion, an `@[endpoints]` module — after
    [Desugar_derive.respan_derived_decl].  Such a diagnostic is the user's:
    the generated code came from a declaration in their file, and a bug in
    the generator (or a derive on a type it cannot serialise) is reported
    nowhere else.  Until 2026-09-13 every diagnostic with this tag was
    filtered out with the stdlib's, so `--check` exited 0 on a generated
    function that used a linear value twice; see
    specs/progress/2026-09-13-generated-code-diagnostics-dropped-at-the-cli.md. *)
let synthetic_file = "<none>"

(** The file tag of the control plane's wiring ([Hot_reload.control_wiring_file],
    "<control>"), which [Topology_gen] splices into a topology app with a
    [control] section.  Its diagnostics were dropped with the stdlib's, so a
    type error in the wiring compiled: the leader's report merge read a field
    of a lambda parameter the checker had typed as the one-field record
    [{ detail : String }] (an error it reported and the driver threw away);
    compiled, the field reads and the `with` update used that one-field layout
    on the real 12-field report and both leader candidates died with SIGSEGV
    (specs/progress/2026-10-01-compiled-record-with-projection-sigsegv.md).
    Its ERRORS are shown now ([user_diag]); a warning or hint there asks for an
    edit the app's author cannot make.  The rest of the generated topology code
    ("<topology>") stays filtered; a role-grant error about a body bound in the
    topology file is reported at the author's function instead. *)
let is_control_wiring_file f = f = March_tir.Hot_reload.control_wiring_file

(** Whether a diagnostic at file [f] belongs to the user's program: the entry
    file, a module loaded as user code (source dir / MARCH_LIB_PATH), a
    string-parsed fixture's spelling, or generated code (above).

    A standard-library file is never the user's unless it is the entry file
    itself (`march --check stdlib/<mod>.march`).  "Is this the stdlib?" is
    answered by [Typecheck_builtins.file_is_stdlib], the same predicate the
    stdlib-only builtin gate uses, so the gate and this filter cannot drift
    apart. *)
(* A dependency grant's manifest (forge.toml), the root project's or, for a
   nested grant, the granting package's: grant diagnostics
   (dep_grant_invalid, a nested granted root, a broken nested grant) point
   at the grant's line there, and must not be filtered out as someone
   else's file. *)
let is_grant_manifest f =
  f <> ""
  && (List.exists (fun (g : March_caps.Dep_grants.grant) -> g.March_caps.Dep_grants.g_manifest = f)
        (March_caps.Dep_grants.active ())
      || List.exists (fun (e : March_caps.Dep_grants.edge) -> e.March_caps.Dep_grants.e_manifest = f)
           (March_caps.Dep_grants.edges ()))

let user_diag_file ~filename ~user_files f =
  f = filename
  || (not (March_typecheck.Typecheck_builtins.file_is_stdlib f)
      && (f = "" || f = "<unknown>" || f = synthetic_file || List.mem f user_files))
  || is_grant_manifest f

(** Whether to show diagnostic [d] to the user.  A HINT inside generated code
    is dropped: a hint asks for an edit (qualify this constructor, rename
    that), and the user cannot edit what a `derive` expanded -- the flat
    constructor namespace makes a derived `Eq` on a type whose constructor
    name the stdlib also uses hint on every run.  Errors and warnings there
    are kept: they are the generator's bugs and the user's problem. *)
let user_diag ~filename ~user_files (d : March_errors.Errors.diagnostic) =
  let f = d.span.March_ast.Ast.file in
  if is_control_wiring_file f then d.severity = March_errors.Errors.Error
  else
    user_diag_file ~filename ~user_files f
    && not (f = synthetic_file && d.severity = March_errors.Errors.Hint)

(* Diagnostics replay (observability plan B7.1): every diagnostic text a
   compile prints to stderr goes through [emit_diag_text], which also keeps
   it in [replay_log].  A successful compile stores the log beside its
   source-level cache entry (Cas.store_diagnostics); a hit on that entry
   prints it again, so a warm build shows the same warnings as a cold one. *)
let replay_log = Buffer.create 1024

let emit_diag_text (s : string) : unit =
  prerr_string s;
  Buffer.add_string replay_log s

(** Render a diagnostic against the file its span points into — an
    imported-module error must not be shown with the entry file's lines.  A
    synthetic span has no source at all (its line number is a counter), so it
    is rendered without an excerpt and says where the code came from. *)
let render_user_diag ~src ~filename ~read_file (d : March_errors.Errors.diagnostic) =
  let f = d.span.March_ast.Ast.file in
  if f = synthetic_file then
    let d = { d with March_errors.Errors.notes =
                       d.March_errors.Errors.notes
                       @ [ "in code generated for this file by a `derive`, `@[endpoints]` or `@[remote]` \
                            declaration; the excerpt cannot be shown" ] } in
    March_errors.Errors.render_diagnostic ~src:"" ~filename d
  else if is_control_wiring_file f then
    (* No file to read (falling through would show the ENTRY file's lines);
       [Topology_gen.parse_decls] parses the text under a one-line header. *)
    let d = { d with March_errors.Errors.notes =
                       d.March_errors.Errors.notes
                       @ [ "in the control plane's generated wiring (lib/desugar/control_wiring.march): \
                            a compiler bug" ] } in
    March_errors.Errors.render_diagnostic
      ~src:("mod TopologyGenerated do\n" ^ March_desugar.Control_wiring_src.text) ~filename:f d
  else
    let (d_src, d_file) =
      if f = filename || f = "" || f = "<unknown>" then (src, filename)
      else
        (* A grant manifest that cannot be read is shown without an
           excerpt, never with the entry file's lines. *)
        (try read_file f with Sys_error _ -> if is_grant_manifest f then "" else src), f
    in
    March_errors.Errors.render_diagnostic ~src:d_src ~filename:d_file d

(* The set of source files the loaded stdlib declarations came from: the
   identity [Typecheck.stdlib_source_files] wants. Lives in the typechecker
   ([Typecheck_builtins.stdlib_span_files]) since every stdlib loader (this
   driver's [Toolchain.load_stdlib], the LSP's) registers what it loaded
   through [Typecheck_builtins.note_stdlib_decls]; the driver still sets the
   ref itself at its own check sites. *)
let stdlib_span_files = March_typecheck.Typecheck_builtins.stdlib_span_files

let stdlib_module_names = March_driver.Cap_static.stdlib_module_names

(** Typecheck [stdlib_decls] once and cache the resulting environment, so a
    combined check/compile can seed pass 1 from it (via
    [Typecheck.check_module_core]'s [?seed_env]) instead of re-typechecking
    the whole stdlib from scratch every invocation — stdlib typecheck alone
    measured ~68% of `forge check`'s wall time on a small (10-file) real
    project, and a large fixed cost even on bigger ones.

    Deliberately NOT the same cache/mechanism as [lib/repl/repl.ml]'s
    `stdlib_tcenv_*.bin`: that one is built by folding [check_decl] over each
    stdlib decl one at a time with no forward-reference prebinding pass, and
    is KNOWN to tolerate real typecheck errors in some stdlib modules (see
    its own comment on `load_decls_into_env` — http_server_listen/ws_recv
    fail under that path and the resulting partial env is used anyway). This
    cache is instead built via the exact same [check_module_core] pass 1/1b/2
    machinery `march --check`/`--compile` already trust for stdlib, just
    applied to stdlib alone first — so a cache hit here is behaviorally
    identical to what today's from-scratch combined check would have done
    for stdlib's own portion, not a reduced approximation of it. *)
let get_stdlib_tc_env ~for_js (stdlib_decls : March_ast.Ast.decl list) =
  (* Keyed on what determines [stdlib_decls] (the stdlib load's directory,
     file digest and target, plus which loaded modules a shadowing filter
     dropped: [Toolchain.stdlib_decls_identity]), not on a Marshal of the
     whole AST, which cost 0.07-0.1 s per compile before the cache was even
     read.  Decls that are not a filtering of the last load fall back to the
     Marshal digest. *)
  let content_hash = match stdlib_decls_identity stdlib_decls with
    | Some h -> h
    | None -> Digest.to_hex (Digest.string (Marshal.to_string stdlib_decls [])) in
  let home = (try Sys.getenv "HOME" with Not_found -> ".") in
  let cache_dir = Filename.concat home ".cache/march" in
  let short_hash = String.sub content_hash 0 16 in
  let js_suffix = if for_js then "_js" else "" in
  (* Keyed on the compiler build too — this is a Marshal of the typecheck env
     record, so a field added to it while stdlib source is unchanged would
     otherwise be read back at the wrong shape.  See the note on the AST
     cache above. *)
  let build_id = String.sub (Lazy.force March_cas.Cas.compiler_identity) 0 12 in
  let cache_path = Filename.concat cache_dir
    (Printf.sprintf "stdlib_tcenv_cli%s_%s_%s.bin" js_suffix build_id short_hash) in
  let type_map : (March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t =
    Hashtbl.create 4096 in
  (* Drop staging files left by processes that died mid-write — the REPL
     sweeps the same shared dir on start, but a user who only ever runs the
     CLI would otherwise never clear them. *)
  March_repl.Repl.sweep_stale_cache_tmps cache_dir;
  (* [next ()] yields the next Marshal-encoded piece, in file order.  The file
     reader and the cold path's in-memory round trip below both go through
     this one decoder, so the two cannot drift apart. *)
  let decode_pieces (rd : < next : 'a. unit -> 'a >) =
        let next () = rd#next () in
        let (cached_env : March_typecheck.Typecheck.env) = next () in
        let (cached_tm : (March_ast.Ast.span * March_typecheck.Typecheck.ty) list) =
          next () in
        (* Restore the two PROCESS-GLOBAL side-tables a from-scratch stdlib
           check would have advanced/populated as a side effect, and that a
           cache hit otherwise skips entirely:
             - [Typecheck._counter]: the fresh-metavar id source. Checking
               stdlib alone burns ~2000 ids; skip that on a cache hit and
               pass 2 (the user's own file) starts allocating from near 0
               instead of continuing where a from-scratch run would have
               left off. The raw id VALUES differ either way (harmless —
               golden fixtures compare via canonical renumbering — see
               test/test_emit_core_ast.ml's [canonicalize]), but which of
               two user-file schemes happens to get the SMALLER raw id can
               flip depending on the counter's starting point, and THAT
               flips their relative order in the emitted `schemes` array
               (sorted by raw id, then canonicalized — canonicalization
               renumbers id VALUES but never reorders arrays). Confirmed via
               a three-way diff (cold / warm / pre-Task-3.1 binary) on
               `--emit-core-ast` of specs/lang/types/accept/
               t07_generic_option_two_types.march: cold and the pre-3.1
               binary agree on scheme order, warm alone disagrees — see
               specs/progress/2026-08-24-interp-perf-phase-3-startup-tcenv-cache.md's
               "Fix round 2" section. [max] rather than a blind overwrite:
               never let a cache read move the counter BACKWARD, which
               could mint an id that collides with one already allocated
               earlier in this same process.
             - [Typecheck._record_names]: a display-only signature->name
               index (never consulted by --emit-core-ast's JSON emitter,
               confirmed by reading [Ast_json.resolved_ty_to_json]'s TRecord
               case — it never touches this table) but DOES feed [pp_ty],
               which renders type names into ordinary diagnostic text. Left
               unrestored, a cache-hit run could render a record type
               structurally where a cold run renders it nominally (or vice
               versa) purely because stdlib's own record declarations never
               ran through [register_record_name] on this process — a
               latent diagnostic-text divergence beyond what actually
               reproduced in the golden corpus. Restored defensively for
               the same reason the round-1 fix insisted on byte-identical
               diagnostics rather than "close enough". *)
        let (cached_counter : int) = next () in
        let (cached_record_names : (string * string option) list) =
          next () in
        (* The stdlib's own type identities and what the type names in its
           files resolved to (Typecheck_nominal): a warm run never walks the
           stdlib, so it gets them from here, exactly as the cold run's check
           of the stdlib left them. *)
        let (cached_seed : March_typecheck.Typecheck.stdlib_seed) = next () in
        March_typecheck.Typecheck.stdlib_seed := cached_seed;
        List.iter (fun (k, v) -> Hashtbl.replace type_map k v) cached_tm;
        if cached_counter > !March_typecheck.Typecheck._counter then
          March_typecheck.Typecheck._counter := cached_counter;
        List.iter (fun (k, v) -> Hashtbl.replace March_typecheck.Typecheck._record_names k v)
          cached_record_names;
        { cached_env with
          March_typecheck.Typecheck.errors = March_errors.Errors.create ();
          type_map }
  in
  let load_from_cache () =
    try
      if Sys.file_exists cache_path then begin
        let ic = open_in_bin cache_path in
        let env = Fun.protect ~finally:(fun () -> close_in_noerr ic)
            (fun () -> decode_pieces (object method next : 'a. unit -> 'a = fun () -> Marshal.from_channel ic end)) in
        Some env
      end else None
    with _ -> None
  in
  match load_from_cache () with
  | Some env -> env
  | None ->
    let dummy_span = March_ast.Ast.{
      file = ""; start_line = 0; start_col = 0; end_line = 0; end_col = 0
    } in
    let synthetic = {
      March_ast.Ast.mod_name = { March_ast.Ast.txt = "StdlibBaseline"; span = dummy_span };
      March_ast.Ast.mod_decls = stdlib_decls;
    } in
    let errors = March_errors.Errors.create () in
    let (_errs, _tm, final_env) =
      March_typecheck.Typecheck.check_module_core ~errors synthetic in
    (* No program sees the stdlib's own diagnostics; MARCH_DEBUG_STDLIB_ERRORS=1
       prints its errors (test_compiler's "the stdlib has no type errors"). *)
    (if Sys.getenv_opt "MARCH_DEBUG_STDLIB_ERRORS" = Some "1" then
       List.iter (fun (d : March_errors.Errors.diagnostic) ->
           if d.severity = March_errors.Errors.Error then
             Printf.eprintf "STDLIBERR %s:%d: %s\n" d.span.March_ast.Ast.file
               d.span.March_ast.Ast.start_line d.message)
         (March_errors.Errors.sorted errors));
    (* Encode the five pieces ONCE, up front.  The cold path hands the typechecker
       the DECODED copy of these exact bytes, never [final_env] itself: a live
       env and its type_map share mutable tvar cells, so the user module's
       pass 2 could link a stdlib fn's generic [Pid('a)] annotation to one
       concrete type and lowering would then emit a different TIR (an extra
       mono clone, shifted lambda uids, a different post-TIR CAS key) than the
       warm path, whose Marshal round trip severs that sharing.  Cold and warm
       must see the same state. *)
    let pieces =
      let tm_list = Hashtbl.fold (fun k v acc -> (k, v) :: acc)
        final_env.March_typecheck.Typecheck.type_map [] in
      let record_names_list =
        Hashtbl.fold (fun k v acc -> (k, v) :: acc)
          March_typecheck.Typecheck._record_names [] in
      [ Marshal.to_string (March_repl.Repl.marshalable_tc_env final_env) [];
        Marshal.to_string tm_list [];
        Marshal.to_string !March_typecheck.Typecheck._counter [];
        Marshal.to_string record_names_list [];
        Marshal.to_string !March_typecheck.Typecheck.stdlib_seed [] ] in
    (try
      mkdir_p cache_dir;
      let tmp = Printf.sprintf "%s.%d.tmp" cache_path (Unix.getpid ()) in
      let oc = open_out_bin tmp in
      (* Same staging discipline as [March_repl.Repl.save_cached_tc_env], and
         for the same reasons: the env is stripped of its unmarshalable
         import-tracker closures before writing, and [Fun.protect] unlinks the
         temp if anything raises, so a failed save cannot leave a zero-byte
         orphan in the shared cache dir. *)
      Fun.protect
        ~finally:(fun () ->
          (try close_out oc with _ -> ());
          if Sys.file_exists tmp then (try Sys.remove tmp with _ -> ()))
        (fun () ->
          List.iter (output_string oc) pieces;
          (* Snapshot the two process-global side-tables RIGHT NOW — the
             point where a from-scratch run would hand off from "stdlib
             checked" to "start checking the user's own file" — so a later
             cache hit can restore them to this exact point. See the long
             comment on [load_from_cache] above for why both matter. *)
          close_out oc;
          Sys.rename tmp cache_path)
    with e ->
      Printf.eprintf
        "[warn] could not save the stdlib typecheck cache (%s); stdlib will be \
         re-typechecked on every invocation\n%!"
        (Printexc.to_string e));
    let rest = ref pieces in
    decode_pieces (object
      method next : 'a. unit -> 'a = fun () ->
        match !rest with
        | p :: tl -> rest := tl; Marshal.from_string p 0
        | [] -> assert false
    end)

(* Substring test used by the MARCH_DUMP_TXT stage filter (see snap_tir). *)
let contains_substring (hay : string) (needle : string) =
  let nh = String.length hay and nn = String.length needle in
  nn = 0 ||
  (let rec go i = i + nn <= nh && (String.sub hay i nn = needle || go (i + 1)) in
   go 0)

let is_linker_file_flag flag =
  flag <> "" && flag.[0] <> '-' && Sys.file_exists flag && not (Sys.is_directory flag)

(* Both the compiled program and the interpreter's shim depend on these
   ordered inputs. NUL-delimit the arguments to distinguish, for example,
   two linker flags from one whose text is their concatenation. *)
let ffi_cas_tag () : string list =
  let file_digest f =
    try Digest.to_hex (Digest.file f) with Sys_error _ -> "" in
  let source = List.rev_map (fun f -> ["c"; f; file_digest f]) !ffi_c_files in
  let input = List.rev_map (fun f ->
    let digest = try Digest.to_hex (Digest.file f) with Sys_error msg ->
      Printf.eprintf "march: reading --ffi-input %s: %s\n" f msg;
      exit 1 in
    ["input"; f; digest]) !ffi_inputs in
  let link = List.rev_map (fun flag ->
    ["link"; flag; if is_linker_file_flag flag then file_digest flag else ""])
    !ffi_link_flags in
  match source @ input @ link with
  | [] -> []
  | entries ->
    let data = String.concat "\000" (List.concat entries) in
    ["ffi:" ^ Digest.to_hex (Digest.string data)]

(* A static archive among the --ffi-link flags: a flag naming an existing
   `.a` file.  That is how forge hands over an [ffi.rust] crate
   (`cargo build --release` produces a staticlib), and how a user links any
   prebuilt static library. *)
let is_static_archive_flag (flag : string) : bool =
  Filename.check_suffix flag ".a" && is_linker_file_flag flag

let shell_linker_flag flag =
  if is_linker_file_flag flag then Filename.quote flag else flag

(* Linker arguments that put EVERY member of [archive] into the interpreter's
   shim .so.  A plain `archive.a` on a `cc -shared` line pulls in only members
   that resolve a symbol something else already references, and the shim
   references none of the archive's symbols (only the interpreter does, by
   dlsym, after the link), so without this the archive contributes nothing
   and every extern it provides is "symbol not found".  Measured 2026-09-28 on
   macOS 26 arm64 and Ubuntu 24.04 arm64 (Docker) with a `forge ffi add-rust`
   crate: -force_load / --whole-archive over an empty stub links, and the
   interpreter then runs the crate's externs with the same output as the
   compiled binary. *)
let force_load_args (archive : string) : string =
  let q = Filename.quote archive in
  if Sys.file_exists "/System/Library/CoreServices"
  then Printf.sprintf "-Wl,-force_load,%s" q
  else Printf.sprintf "-Wl,--whole-archive %s -Wl,--no-whole-archive" q

(* Interpreter FFI (Phase 4 / Gap 1): provide the runtime .so so extern calls
   can be resolved dynamically, and — if ffi_c_files are present (from
   --ffi-c or forge.toml [ffi]) or a static archive is linked (--ffi-link
   <lib.a>, e.g. forge's [ffi.rust] crate) — build them into a temp .so and
   tell the interpreter to dlopen it.  A `.a` cannot be dlopen'ed, so each
   archive is force-loaded whole into the shim ([force_load_args]); with no C
   sources at all the shim is an empty stub that exists only to carry the
   archives.  An explicit --ffi-so path takes precedence.
   Shared by every interpreter entry point (plain `march file.march` and
   `march test`) so FFI shims resolve the same way in both. *)
let setup_interpreter_ffi () =
  March_eval.Eval.ffi_runtime_so := (fun () -> Some (ensure_runtime_so ()));
  let archives = List.filter is_static_archive_flag (List.rev !ffi_link_flags) in
  match !March_eval.Eval.ffi_shim_so with
  | Some _ -> ()  (* already set explicitly via --ffi-so *)
  | None when !ffi_c_files = [] && archives = [] -> ()  (* nothing to load *)
  | None ->
    (* Build a content-addressed temp path for the shim .so *)
    let home = (try Sys.getenv "HOME" with Not_found -> ".") in
    let cache_dir = Filename.concat home ".cache/march" in
    mkdir_p cache_dir;
    let key = String.sub
      (Digest.to_hex (Digest.string (String.concat ":" ("force-load-v1" :: ffi_cas_tag ()))))
      0 16 in
    let so_path = Filename.concat cache_dir ("march_ffi_shim_" ^ key ^ ".so") in
    if not (Sys.file_exists so_path) then begin
      (* Find the runtime dir for the -I flag (march_ffi.h lives there) *)
      let runtime_dir_opt =
        Option.map Filename.dirname (find_runtime_file "march_runtime.c")
      in
      let inc_flag = match runtime_dir_opt with
        | Some d -> Printf.sprintf " -I%s" (Filename.quote d)
        | None -> ""
      in
      let src_files =
        if !ffi_c_files <> [] then
          String.concat " " (List.rev_map Filename.quote !ffi_c_files)
        else begin
          (* Archives only: `cc` needs at least one input, so compile an
             empty stub the archives are force-loaded around. *)
          let stub = Filename.concat cache_dir ("march_ffi_stub_" ^ key ^ ".c") in
          if not (Sys.file_exists stub) then begin
            let oc = open_out stub in
            output_string oc "/* march: interpreter FFI shim stub for --ffi-link archives */\n";
            close_out oc
          end;
          Filename.quote stub
        end in
      (* Link flags from forge.toml [ffi] link (e.g. -lsqlite3) — the shim's
         own C code needs these resolved same as a native `forge build`;
         without them, symbols the shim calls into a system library for
         (not march runtime symbols, which resolve at dlopen time via
         RTLD_GLOBAL) are undefined and the whole shim fails to dlopen. *)
      let all_flags = List.rev !ffi_link_flags in
      let other_flags = String.concat " "
        (List.map shell_linker_flag (List.filter (fun f -> not (is_static_archive_flag f)) all_flags)) in
      let tmp = Printf.sprintf "%s.%d.tmp" so_path (Unix.getpid ()) in
      (* On macOS, shim symbols reference runtime functions (e.g. march_str_borrow)
         that are not available at .so link time — they'll be resolved at dlopen
         time via RTLD_GLOBAL. Pass -undefined dynamic_lookup on Darwin. *)
      let platform_flags =
        match Sys.getenv_opt "MARCH_FFI_SHIM_LDFLAGS" with
        | Some f -> " " ^ f   (* explicit override *)
        | None ->
          (* Detect macOS via the existence of /System/Library/CoreServices *)
          if Sys.file_exists "/System/Library/CoreServices"
          then " -undefined dynamic_lookup"
          else ""
      in
      (* The archives.  One is force-loaded whole into the shim
         ([force_load_args]).  Several cannot share one link: each Rust
         staticlib bundles its own copy of the Rust standard library, so two
         force-loaded crates define the same symbols twice and the shim failed
         to link (a project with a tokenizer crate and an image crate got no
         native code in the REPL at all).  Each then goes into a shared
         library of its own, which the shim links against: the shim's dlopen
         loads them, and dlsym on the shim searches them too. *)
      let side_libs = ref [] in
      let archive_rc = ref 0 in
      let archive_flags =
        match List.filter is_static_archive_flag all_flags with
        | [] -> ""
        | [ one ] -> force_load_args one
        | several ->
          String.concat " " (List.mapi (fun i a ->
              let lib = Printf.sprintf "%s.archive%d.so" so_path i in
              let lib_tmp = Printf.sprintf "%s.%d.tmp" lib (Unix.getpid ()) in
              let soname =
                if Sys.file_exists "/System/Library/CoreServices" then ""
                else Printf.sprintf " -Wl,-soname,%s" (Filename.quote lib) in
              let stub = Filename.concat cache_dir ("march_ffi_stub_" ^ key ^ ".c") in
              if not (Sys.file_exists stub) then begin
                let oc = open_out stub in
                output_string oc "/* march: interpreter FFI shim stub for --ffi-link archives */\n";
                close_out oc
              end;
              let rc = Sys.command (Printf.sprintf
                  "cc -shared -fPIC%s%s%s %s %s -o %s %s 2>&1"
                  platform_flags (install_name_flag lib) soname (Filename.quote stub)
                  (force_load_args a) (Filename.quote lib_tmp) other_flags) in
              if rc <> 0 then (if !archive_rc = 0 then archive_rc := rc)
              else (try Sys.rename lib_tmp lib with Sys_error _ -> ());
              side_libs := lib :: !side_libs;
              Filename.quote lib) several) in
      let link_flags = archive_flags ^ " " ^ other_flags in
      let cmd = Printf.sprintf
        "cc -shared -O2 -fno-strict-aliasing -fwrapv -fPIC%s%s%s %s -o %s %s 2>&1"
        platform_flags (install_name_flag so_path) inc_flag src_files tmp link_flags in
      let rc = if !archive_rc <> 0 then !archive_rc else Sys.command cmd in
      if rc <> 0 then
        Printf.eprintf "march: warning: failed to compile FFI shim sources \
                        to .so (exit %d) — interpreter will not find shim symbols\n" rc
      else begin
        (try Sys.rename tmp so_path
         with Sys_error _ ->
           (try Sys.remove tmp with Sys_error _ -> ()))
      end
    end;
    if Sys.file_exists so_path then
      March_eval.Eval.ffi_shim_so := Some so_path

(* [own_caps_of_this_module env m] — the module's OWN inferred capability
    set, filtered to functions this file declares.

    Two traps this exists to avoid, both previously shipped:
    - [fn_capability_closures] folds in transitively-imported module needs,
      which makes the union app-invariant;
    - even [fn_own_capability_closures] is keyed over EVERY function the
      typechecker saw, including linked stdlib, so it must be filtered to this
      file or a pure program reports "needs everything".

    Read by --cap-sandbox (the embedded profile's grant set).  Until #225 the
    --cap-strict ceiling read it too; the ceiling's used-set is now
    attribution-only.

    The [belongs] filter collects EVERY key shape
    [fn_own_capability_closures] can produce for this file's declarations —
    bare [DFn]/[DLet] names, dotted nested-module names, impl methods'
    "[Prefix.]Iface$Ty.method" manglings, actor handlers' bare synthesized
    "Actor_Msg" names, and the bare dispatch node an impl emits.  It was
    [DFn]-only until 2026-08-08
    (2026-08-06-cap-sandbox-belongs-filter-misses-non-dfn-keys.md), which made
    the sandbox profile UNDER-grant: a program whose only write lived in a
    module-level [let] embedded a pure program's profile and was denied at
    runtime by its own sandbox.  Pinned by test_cap_sandbox_profile's "widens
    the profile" fixtures, one per key shape.

    NOT shared with `march caps` — that goes through
    [run_check_cmd ~emit_caps:true] with its OWN [belongs], keyed on the
    module names the listed files declare (its keys are never entry-unwrapped,
    so the predicates cannot be unified without unifying the key economy).
    Do not restore the pre-2026-08-06 sharing claim without actually sharing
    the predicate.

    [stdlib_files] must list the files whose declarations are the standard
    library's (see [stdlib_span_files]).  The callers pass [desugared] AFTER
    the stdlib prepend — it has to be that module, since that is what gets
    lowered — so the prelude's own top-level functions (`println`, `debug`, …)
    ride in the entry module's decl list.  Without this filter they were
    registered as functions "this file declares", and their capabilities were
    credited to the user's module: measured, `mod M do fn main() do () end end`
    reported IO.Console, which made --cap-strict reject the emptiest possible
    program (IO.Console in the used set with no attributed owner reads as
    "cannot be attributed to any module").  Same gate the typechecker's Check
    1b uses, for the same reason. *)

let user_fn_names_of = March_driver.Cap_static.user_fn_names_of
let is_user_tir_fn = March_driver.Cap_static.is_user_tir_fn

(* MIRRORS the local [impl_ty_key] inside Typecheck's [check_module_needs] —
   the producer of the "Iface$Ty.method" closure keys this file must match.
   Four stable arms; if a fifth impl-target shape ever lands there, the
   "impl method widens the profile" fixture in test_cap_sandbox_profile is
   the drift alarm (its key stops belonging and the grant disappears). *)
let impl_ty_key_of (t : March_ast.Ast.ty) : string =
  match t with
  | March_ast.Ast.TyCon (n, _) -> n.March_ast.Ast.txt
  | March_ast.Ast.TyTuple tys -> Printf.sprintf "$Tuple%d" (List.length tys)
  | March_ast.Ast.TyRecord _ -> "$Record"
  | _ -> "$Unknown"

let own_caps_of_this_module ~stdlib_files typecheck_env
    (m : March_ast.Ast.module_) : string list =
  let own = March_typecheck.Typecheck.fn_own_capability_closures typecheck_env in
  let is_stdlib (sp : March_ast.Ast.span) =
    List.mem sp.March_ast.Ast.file stdlib_files
  in
  let own_keys = Hashtbl.create 64 in
  (* [prefix] follows [check_module_needs]'s [cap_qname] convention: empty at
     the entry level (the entry module is unwrapped), dotted below. *)
  let qname prefix leaf = if prefix = "" then leaf else prefix ^ "." ^ leaf in
  let add prefix leaf = Hashtbl.replace own_keys (qname prefix leaf) () in
  let rec walk prefix decls =
    List.iter (fun (d : March_ast.Ast.decl) ->
        match d with
        | March_ast.Ast.DFn (fd, sp) ->
          if not (is_stdlib sp) then
            add prefix fd.March_ast.Ast.fn_name.March_ast.Ast.txt
        | March_ast.Ast.DLet (_, b, sp) ->
          (match b.March_ast.Ast.bind_pat with
           | March_ast.Ast.PatVar n when not (is_stdlib sp) ->
             add prefix n.March_ast.Ast.txt
           | _ -> ())
        | March_ast.Ast.DImpl (idef, sp) ->
          if not (is_stdlib sp) then begin
            let ty_key = impl_ty_key_of idef.March_ast.Ast.impl_ty in
            List.iter (fun ((mn : March_ast.Ast.name), _) ->
                add prefix
                  (idef.March_ast.Ast.impl_iface.March_ast.Ast.txt
                   ^ "$" ^ ty_key ^ "." ^ mn.March_ast.Ast.txt);
                (* The bare dispatch node ([check_module_needs] emits it when
                   no DFn shares the name; adding it unconditionally is safe —
                   when a DFn does share it, the DFn arm already added it). *)
                add prefix mn.March_ast.Ast.txt)
              idef.March_ast.Ast.impl_methods
          end
        | March_ast.Ast.DActor (_, name, actor, sp) ->
          (* Handler closures are keyed by the DECLARING MODULE
             ("Sub.Weeble_Zorp"), same as a sibling [DFn] — see
             [check_module_needs]'s DActor branch, which stopped keying them
             bare so that two same-named actors in different modules get
             DISTINCT closures.  The actor-NAME node (which carries `init`'s
             caps) is keyed the same way, and is added here too: an `init` that
             writes a file must widen the sandbox profile. *)
          if not (is_stdlib sp) then begin
            add prefix name.March_ast.Ast.txt;
            List.iter (fun (h : March_ast.Ast.actor_handler) ->
                add prefix
                  (name.March_ast.Ast.txt ^ "_"
                   ^ h.March_ast.Ast.ah_msg.March_ast.Ast.txt))
              (March_ast.Ast.actor_body_handlers actor)
          end
        | March_ast.Ast.DMod (nm, _, inner, _) ->
          walk (qname prefix nm.March_ast.Ast.txt) inner
        | _ -> ()) decls
  in
  walk "" m.March_ast.Ast.mod_decls;
  let belongs qname = Hashtbl.mem own_keys qname in
  (* `main`'s `needs` clause is the program's grant, as its `Cap` parameters
     were before ocap phase 7b (their types counted among `main`'s own caps):
     what the program asked for is what the profile allows.  Only `main`'s:
     another function's clause is a bound on it, not a use. *)
  let main_request =
    List.concat_map (function
        | March_ast.Ast.DFn (fd, _) when fd.March_ast.Ast.fn_name.March_ast.Ast.txt = "main" -> (
          match fd.March_ast.Ast.fn_needs with
          | Some (paths, _) ->
            List.map (fun (p, _) ->
                String.concat "." (List.map (fun (n : March_ast.Ast.name) -> n.March_ast.Ast.txt) p))
              paths
          | None -> [])
        | _ -> []) m.March_ast.Ast.mod_decls
  in
  main_request
  @ List.concat_map (fun (qname, cs) -> if belongs qname then cs else []) own
  |> List.sort_uniq String.compare
  |> March_caps.Cap_lattice.normalize
  |> List.sort String.compare

(* --refine-report: bin/main.ml prepends the full stdlib into every module
   before checking it (see stdlib_decls below), so the raw ledger is
   dominated by stdlib obligations and a single unlabelled count would tell a
   user nothing about their own program. Report the user-code slice AND the
   whole-ledger (user + stdlib) slice, clearly labelled, using the same
   "is this span in a file we loaded as user code" test the diagnostic
   printer uses just below each check_module call site. *)
let print_refine_report ~filename ~user_files () =
  let is_user_span (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || f = "" || f = "<unknown>" || List.mem f user_files
  in
  (* Keyed on [Obligation.reason_name] (a payload-free slug), NOT the whole
     [reason] value: [Alias_withdrawn] and [Unconstrained_subject] both carry
     a NAME in their payload (the withdrawn spelling; the unconstrained
     symbol), so keying on the raw variant makes every distinct payload its
     own bucket — one `skipped (unconstrained-subject)` line per distinct
     variable name instead of one line for the cause.  [reason_name] exists
     precisely to avoid this (see its own comment in obligation.ml); [Alias_
     withdrawn]'s doc comment predicted the bug and judged it cosmetic for a
     rare cause, which is wrong for the far more common
     [Unconstrained_subject] — this fixes both at once. *)
  let summarize obligations =
    let proved = ref 0 and violated = ref 0 and trusted = ref 0 in
    let skips : (string, int) Hashtbl.t = Hashtbl.create 8 in
    List.iter
      (fun (o : March_refinecheck.Obligation.t) ->
        match o.verdict with
        | March_refinecheck.Obligation.Proved -> incr proved
        | March_refinecheck.Obligation.Violated -> incr violated
        | March_refinecheck.Obligation.Trusted -> incr trusted
        | March_refinecheck.Obligation.Skipped r ->
          let name = March_refinecheck.Obligation.reason_name r in
          Hashtbl.replace skips name (1 + Option.value ~default:0 (Hashtbl.find_opt skips name)))
      obligations;
    (!proved, !violated, !trusted, Hashtbl.fold (fun name n acc -> (name, n) :: acc) skips [])
  in
  (* A postcondition (a function's own return type) and a precondition (a
     callee's declared param type, checked at the call site) are the same
     kind of obligation to the headline totals; the `by kind:` line
     ([Obligation.by_kind_line]) names the split. *)
  let print_block label obligations =
    let proved, violated, trusted, skips = summarize obligations in
    let skipped = List.fold_left (fun a (_, n) -> a + n) 0 skips in
    Printf.eprintf "refinement obligations (%s): %d proved, %d violated, %d trusted, %d skipped\n"
      label proved violated trusted skipped;
    List.iter
      (fun (name, n) -> Printf.eprintf "  skipped (%s): %d\n" name n)
      (List.sort compare skips);
    prerr_endline (March_refinecheck.Obligation.by_kind_line obligations)
  in
  let all_obligations = March_refinecheck.Obligation.all () in
  let user_obligations = List.filter (fun (o : March_refinecheck.Obligation.t) -> is_user_span o.span) all_obligations in
  print_block "user code" user_obligations;
  print_block "user + stdlib" all_obligations

(* --termination-report: Refine_term's per-unit rows for user code, over the
   same desugared, stdlib-prepended module the refinement checker sees, so a
   call into a nested module resolves under its qualified spelling.  Units
   are filtered with the [is_user_span] test of [print_refine_report]. *)
let print_termination_report ~filename ~user_files ~type_map (m : March_ast.Ast.module_) =
  let is_user_span (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || f = "" || f = "<unknown>" || List.mem f user_files
  in
  let t =
    March_refinecheck.Refine_term.analyze ~type_map
      ~entry_file:m.March_ast.Ast.mod_name.March_ast.Ast.span.March_ast.Ast.file
      ~file_mod:m.March_ast.Ast.mod_name.March_ast.Ast.txt m.March_ast.Ast.mod_decls
  in
  List.iter prerr_endline (March_refinecheck.Refine_term.report_lines ~is_user:is_user_span t)

(* --refine-report-sites: the ledger's skips, one line each, most useful when
   deciding which incompleteness to work on next.  Same user-code/whole-ledger
   split and the same [is_user_span] test as [print_refine_report]; the
   whole-ledger half is labelled per line rather than in a second block, since
   the point of this flag is to sort and group the lines with ordinary shell
   tools. *)
let print_refine_report_sites ~filename ~user_files () =
  let is_user_span (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || f = "" || f = "<unknown>" || List.mem f user_files
  in
  List.iter
    (fun (o : March_refinecheck.Obligation.t) ->
      match o.verdict with
      | March_refinecheck.Obligation.Skipped r ->
        let span = o.span in
        let kind =
          match o.kind with
          | March_refinecheck.Obligation.Precondition -> "precondition"
          | March_refinecheck.Obligation.Postcondition -> "postcondition"
          | March_refinecheck.Obligation.Division -> "division"
          | March_refinecheck.Obligation.Termination -> "termination"
          | March_refinecheck.Obligation.Overflow -> "overflow"
          | March_refinecheck.Obligation.Assertion -> "assertion"
        in
        Printf.eprintf "skip\t%s\t%s:%d:%d\t%s\t%s\t%s\t%s\n"
          (if is_user_span span then "user" else "stdlib")
          span.March_ast.Ast.file span.March_ast.Ast.start_line
          span.March_ast.Ast.start_col
          (March_refinecheck.Obligation.reason_name r)
          kind o.callee o.predicate
      | _ -> ())
    (March_refinecheck.Obligation.all ())

(* Lemma erasure (reflection design §4.5): every path that runs code removes
   `@[lemma]` calls and bodies after typechecking, independent of any proof
   verdict.  [lemma_env] is built over the whole program (stdlib included),
   so a name another declaration also binds is never erased. *)
let lemma_reserved =
  (* Built once: [reserved_by] fills a table from the builtin lists, and
     applying it to [n] inside the closure rebuilt that table per query. *)
  March_desugar.Lemma_erase.reserved_by
    (List.map fst March_typecheck.Typecheck_builtins.builtin_bindings
     @ List.map fst March_typecheck.Typecheck_builtins.builtin_interface_bindings)

(* Ghost code (lib/desugar/ghost.ml) is erased right after lemmas, by the
   same name-resolution rule.  The typechecker has already reported a ghost
   name that collides with another binding; a check seeded without the
   stdlib cannot see one there, so the erasure refuses rather than leave a
   ghost argument in the running program. *)
let module_exports path =
  Option.map
    (fun (me : March_modules.Module_registry.module_exports) ->
      List.filter_map
        (fun (e : March_modules.Module_registry.export_entry) -> if e.ex_public then Some e.ex_name else None)
        me.me_entries)
    (March_modules.Module_registry.ensure_loaded path)

let erase_ghost ?errors ~top ~(whole : March_ast.Ast.decl list) (decls : March_ast.Ast.decl list) =
  try March_desugar.Ghost.erase ~reserved:lemma_reserved ~exports:module_exports ~top ~whole decls
  with March_desugar.Ghost.Not_erasable (sp, msg) -> (
    match errors with
    (* The typechecker already reported it, and the driver stops on that
       before anything lowers. *)
    | Some errors
      when List.exists
             (fun (d : March_errors.Errors.diagnostic) ->
               let c = March_errors.Errors.Code.slug_of d.March_errors.Errors.code in
               c = March_errors.Errors.Code.ghost_in_runtime || c = March_errors.Errors.Code.ghost_misuse)
             errors.March_errors.Errors.diagnostics -> decls
    (* Otherwise nothing downstream would stop a program whose ghost code
       could not be removed, so stop here. *)
    | _ ->
      Printf.eprintf "%s:%d:%d: error: %s [%s]\n%!" sp.March_ast.Ast.file sp.March_ast.Ast.start_line
        sp.March_ast.Ast.start_col msg March_errors.Errors.Code.ghost_misuse;
      exit 1)

let erase_lemmas_in ?errors ~(whole : March_ast.Ast.module_) (m : March_ast.Ast.module_) : March_ast.Ast.module_ =
  let env = March_desugar.Lemma_erase.env_of_decls ~reserved:lemma_reserved whole.March_ast.Ast.mod_decls in
  let decls = March_desugar.Lemma_erase.erase_module_with env m.March_ast.Ast.mod_decls in
  { m with
    March_ast.Ast.mod_decls =
      erase_ghost ?errors ~top:whole.March_ast.Ast.mod_name.March_ast.Ast.txt ~whole:whole.March_ast.Ast.mod_decls decls }

let erase_lemmas ?errors (m : March_ast.Ast.module_) : March_ast.Ast.module_ =
  let decls = March_desugar.Lemma_erase.erase_module ~reserved:lemma_reserved m.March_ast.Ast.mod_decls in
  { m with
    March_ast.Ast.mod_decls =
      erase_ghost ?errors ~top:m.March_ast.Ast.mod_name.March_ast.Ast.txt ~whole:m.March_ast.Ast.mod_decls decls }

(* --refine-report-sites=all (reflection design §6.1): one line per
   obligation of any verdict, so a run can be compared site by site against a
   baseline (`scripts/refine-oracle.sh monotone`).  A skip keeps the bare
   flag's columns (reason slug before kind); the other verdicts have no
   reason column:
     proved|violated|trusted <TAB> user|stdlib <TAB> file:line:col <TAB> kind <TAB> callee <TAB> predicate *)
let print_refine_report_sites_all ~filename ~user_files () =
  let module O = March_refinecheck.Obligation in
  let is_user_span (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || f = "" || f = "<unknown>" || List.mem f user_files
  in
  List.iter
    (fun (o : O.t) ->
      let span = o.span in
      let kind =
        match o.kind with
        | O.Precondition -> "precondition"
        | O.Postcondition -> "postcondition"
        | O.Division -> "division"
        | O.Termination -> "termination"
        | O.Overflow -> "overflow"
        | O.Assertion -> "assertion"
      in
      let slice = if is_user_span span then "user" else "stdlib" in
      let loc =
        Printf.sprintf "%s:%d:%d" span.March_ast.Ast.file span.March_ast.Ast.start_line
          span.March_ast.Ast.start_col
      in
      match o.verdict with
      | O.Skipped r ->
        Printf.eprintf "skip\t%s\t%s\t%s\t%s\t%s\t%s\n" slice loc (O.reason_name r) kind o.callee
          o.predicate
      | v ->
        (* A stage-2 proof (reflection §2.4) names the definitions it used. *)
        let uses = match O.uses_of o with [] -> "" | us -> "\tuses: " ^ String.concat ", " us in
        Printf.eprintf "%s\t%s\t%s\t%s\t%s\t%s%s\n" (O.verdict_name v) slice loc kind o.callee
          o.predicate uses)
    (O.all ())

(* --reflect-report (reflection design §2.4, phase 0): which user functions
   would be reflected, and the first R-rule blocking each one that is not
   (lib/refinecheck/refine_reflect.ml).  Run AFTER [Division_safety], whose
   [Division] verdicts R4 reads from the ledger.  Inert: nothing else reads
   the analysis. *)
let reflect_rows ~type_map ~certs ~(recheck : unit -> unit)
    (m : March_ast.Ast.module_) : March_refinecheck.Refine_reflect.row list =
  let module RR = March_refinecheck.Refine_reflect in
  let module RT = March_refinecheck.Refine_term in
  (* R2 needs a certificate for every recursive SCC of user code. The
     refinement pass can supply them if its walk covered all metric sites
     the report needs. Any extra metric obligations are checked against a
     scratch ledger so they stay out of the program's refinement report. *)
  let certs =
    if !RT.check_all then Hashtbl.copy RT.last_certs
    else match certs with
    | Some cs -> cs
    | None ->
      let saved = Hashtbl.copy RT.last_certs in
      RT.check_all := true;
      Fun.protect
        ~finally:(fun () ->
          RT.check_all := false;
          Hashtbl.reset RT.last_certs;
          Hashtbl.iter (Hashtbl.replace RT.last_certs) saved)
        (fun () ->
          March_refinecheck.Obligation.with_scratch (fun () ->
              recheck ();
              Hashtbl.copy RT.last_certs))
  in
  let module O = March_refinecheck.Obligation in
  let module RE = March_refinecheck.Refine_encode in
  let t =
    March_refinecheck.Refine_term.analyze ~type_map
      ~entry_file:m.March_ast.Ast.mod_name.March_ast.Ast.span.March_ast.Ast.file
      ~file_mod:m.March_ast.Ast.mod_name.March_ast.Ast.txt m.March_ast.Ast.mod_decls
  in
  let ne = Hashtbl.create 64 in
  List.iter (fun sp -> Hashtbl.replace ne sp ()) !March_typecheck.Typecheck.last_nonexhaustive_match_spans;
  let inputs =
    { RR.certs = Hashtbl.find_opt certs;
      nonexhaustive = Hashtbl.mem ne;
      division =
        (fun sp ->
          match List.filter (fun (o : O.t) -> o.O.kind = O.Division) (O.obligations_at sp) with
          (* No ledger entry (a module without `cap no_panic`): the encoder
             decided it on the template; its R4 verdict replaces the row's
             below. *)
          | [] -> Some O.Proved
          | os ->
            if List.for_all (fun (o : O.t) -> o.O.verdict = O.Proved) os then Some O.Proved
            else Some (List.hd os).O.verdict);
      type_map = Some type_map;
      vocab = (fun s -> s = "len" || List.mem s RE.set_vocabulary || RE.ctor_of_tester s <> None);
      pred_fn = (fun s -> s = "len" || RE.known_predicate_fn s) }
  in
  List.map
    (fun (r : RR.row) ->
      match r.RR.r_verdict, Hashtbl.find_opt RR.encoder_blocked r.RR.r_span with
      | RR.Reflected _, Some txt when String.length txt > 3 && String.sub txt 0 3 = "R4:" ->
        { r with RR.r_verdict = RR.Blocked { RR.b_rule = 4; b_text = String.sub txt 3 (String.length txt - 3); b_span = r.RR.r_span } }
      | _ -> r)
    (RR.analyze inputs t m.March_ast.Ast.mod_decls)

let user_span ~filename ~user_files (span : March_ast.Ast.span) =
  let f = span.March_ast.Ast.file in
  f = filename || f = "" || f = "<unknown>" || List.mem f user_files

let print_reflect_report ~filename ~user_files ~type_map ~certs ~recheck m =
  List.iter prerr_endline
    (March_refinecheck.Refine_reflect.report_lines ~is_user:(user_span ~filename ~user_files)
       (reflect_rows ~type_map ~certs ~recheck m))

(* --law-coverage (specs/2026-11-04-law-coverage-design.md §4): the lemma table
   is read BEFORE [reflect_rows], whose fallback can rebuild it. *)
let print_law_coverage ~filename ~user_files ~type_map ~certs ~recheck ~file_mod m =
  let module LC = March_refinecheck.Law_coverage in
  let in_stdlib sp = March_typecheck.Typecheck_builtins.file_is_stdlib sp.March_ast.Ast.file in
  let lemmas = !March_refinecheck.Refine_check.lemma_defs in
  (* User lemmas may mention library functions. Keep the library baseline
     independent of the caller chosen as the entry point. *)
  let lemmas =
    if !law_coverage_stdlib then
      List.filter (fun (_, (fd : March_ast.Ast.fn_def), _) -> in_stdlib fd.fn_name.span) lemmas
    else lemmas
  in
  let rows = reflect_rows ~type_map ~certs ~recheck m in
  let entries =
    LC.entries ~stdlib_inventory:!law_coverage_stdlib ~file_mod ~entry_file:filename ~rows ~lemmas ~decls:m.March_ast.Ast.mod_decls
      ~is_user:
        (if !law_coverage_stdlib then in_stdlib
         else if !law_coverage_all then user_span ~filename ~user_files
         else fun sp -> sp.March_ast.Ast.file = filename)
  in
  (* --law-strength (§5): an edit typechecks when each pair of sites it puts
     in each other's place has one type in the checked module's type map. *)
  let strength =
    if not !law_strength then fun _ -> None
    else begin
      let ty_at sp =
        Option.map
          (fun t -> March_typecheck.Typecheck.pp_ty (March_typecheck.Typecheck.repr t))
          (Hashtbl.find_opt type_map sp)
      in
      let typecheck (e : March_refinecheck.Law_strength.edit) =
        List.for_all
          (fun (a, b) -> match ty_at a, ty_at b with Some x, Some y -> x = y | _ -> false)
          e.March_refinecheck.Law_strength.ed_same_type
      in
      let laws_of names = List.filter (fun (q, _, _) -> List.mem q names) lemmas in
      let verdicts =
        List.filter_map
          (fun (e : LC.entry) ->
            match e.LC.e_status with
            | LC.Covered _ ->
              Some
                ( e,
                  March_refinecheck.Law_strength.judge ~module_:m ~name:e.LC.e_qname ~laws:(laws_of e.LC.e_laws)
                    ~typecheck e.LC.e_fd )
            | _ -> None)
          entries
      in
      fun e -> List.assq_opt e verdicts
    end
  in
  if !law_coverage_core then
    List.iter print_endline (LC.json_lines ~strength ~core:(March_dump.Ast_json.function_to_json ~types:type_map) entries)
  else if !law_coverage_json then List.iter print_endline (LC.json_lines ~strength entries)
  else List.iter prerr_endline (LC.report_lines ~strength entries)

(* --reflect-deps (reflection §7.2): the D17 hash of every reflected user
   function, then of every reflected function in the frontier of a stage-2
   query this check ran, each `<kind>\t<file>\t<name>\t<hash>`, sorted. *)
let print_reflect_deps ~filename ~entry_mod ~user_files () =
  let module RS = March_refinecheck.Reflect_state in
  let is_user f = f = filename || List.mem f user_files
                  || not (March_typecheck.Typecheck_builtins.file_is_stdlib f) in
  (* Review round 2: every row names its function by its QUALIFIED name (the
     entry module's own functions print unqualified, so they get its name
     back: `A.need` here is `Util.A.need` in a dependant's check).  The
     logic and contract hashes cover source text from the bare name on, so
     twin definitions in two nested modules (`Util.A.need`, `Util.B.need`)
     share a hash; the LSP matches (file, name, hash), so the name tells
     them apart.  The hash stays the D17 hash a query's `; reflect` line
     carries. *)
  let qualified file name =
    if file = filename && not (String.starts_with ~prefix:(entry_mod ^ ".") name) then entry_mod ^ "." ^ name
    else name in
  let line kind file name h =
    let q = qualified file name in
    Printf.sprintf "%s\t%s\t%s\t%s" kind file q h in
  let row kind sym =
    match Hashtbl.find_opt RS.sym_origin sym, Hashtbl.find_opt RS.logic_hash sym with
    | Some (name, file), Some h -> Some (line kind file name h)
    | _ -> None
  in
  let defs =
    Hashtbl.fold (fun sym (_, file) acc -> if is_user file then sym :: acc else acc) RS.sym_origin []
    |> List.filter_map (row "reflect-def") |> List.sort_uniq compare in
  let deps =
    Hashtbl.fold (fun sym () acc -> sym :: acc) RS.check_frontier []
    |> List.filter_map (row "reflect-dep") |> List.sort_uniq compare in
  (* The contract of every user function, and of every function of another
     user file the entry file reaches through calls (review round 1): a
     callee's refinement contract and reflectability enter a caller's proof
     with no body in a frontier, and a callee's reflectability rests on its
     own callees. *)
  let user_file f = f <> "<none>" && is_user f in
  let crow kind (file, name, h) =
    if user_file file then Some (line kind file name h) else None in
  let cdefs =
    List.filter_map (crow "reflect-cdef") (Array.to_list (Lazy.force !RS.contract_defs)) |> List.sort_uniq compare in
  let cdeps = List.filter_map (crow "reflect-cdep") (RS.contract_reach filename) |> List.sort_uniq compare in
  (* Lemmas (phase 2): a lemma's text and whether it was admitted, so a
     dependency lemma that changes or stops proving re-checks its callers. *)
  let lemma_hash (_, _, d, admitted) = Printf.sprintf "lemma:%s:%s" d (if admitted then "admitted" else "unproved") in
  let rows = !March_refinecheck.Refine_check.lemma_rows in
  let ldefs =
    List.filter_map
      (fun ((file, name, _, _) as r) -> if user_file file then Some (line "lemma-def" file name (lemma_hash r)) else None)
      rows
    |> List.sort_uniq compare
  in
  let ldeps =
    List.filter_map
      (fun (file, name) ->
        match List.find_opt (fun (f, n, _, _) -> f = file && n = name) rows with
        | Some r when user_file file -> Some (line "lemma-dep" file name (lemma_hash r))
        | _ -> None)
      !March_refinecheck.Refine_check.lemma_called
    |> List.sort_uniq compare
  in
  List.iter prerr_endline (defs @ deps @ cdefs @ cdeps @ ldefs @ ldeps)

(* --reflect-parity (reflection §9.2, D16): the parity net over the
   reflected functions of user code; its lines on stderr, exit 1 on RED (a
   mismatch or an interpreter failure). *)
let run_reflect_parity ~filename ~user_files () =
  let is_user f = f = filename || List.mem f user_files
                  || not (March_typecheck.Typecheck_builtins.file_is_stdlib f) in
  let lines, red = March_refinecheck.Reflect_parity.run ~is_user () in
  List.iter prerr_endline lines;
  if red then begin
    prerr_endline "parity: RED (a reflected function's logic definition disagrees with the program; this is a compiler bug)";
    exit 1
  end

(* --lemma-test (specs/todos/2026-11-02-lemma-uses-beyond-refinement.md
   ideas 1 and 2): every lemma of the entry file has its theorem evaluated
   on the parity net's inputs in the interpreter, and each admitted one again
   in a compiled harness program.  Its lines on stderr; exit 1 on RED (a
   counterexample to an unproved lemma, or a proved one false somewhere). *)
let run_lemma_test ~filename ~entry_mod () =
  let compile_run src =
    let dir = Filename.temp_dir "march_lemma_test_" "" in
    let entry = Filename.concat dir "lemma_harness.march" in
    Out_channel.with_open_bin entry (fun oc -> output_string oc src);
    let read f = try In_channel.with_open_bin f In_channel.input_all with Sys_error _ -> "" in
    (* The entry file's directory joins the library path, so the harness's
       `use` finds its module (a directory already listed is not repeated). *)
    let real d = try Unix.realpath d with Unix.Unix_error _ -> d in
    let own = real (Filename.dirname filename) in
    let lib =
      match Sys.getenv_opt "MARCH_LIB_PATH" with
      | Some l -> List.filter (( <> ) "") (String.split_on_char ':' l)
      | None -> []
    in
    let lib = if List.exists (fun d -> real d = own) lib then lib else lib @ [ own ] in
    let exe = Filename.concat dir "lemma_harness" in
    let cout = Filename.concat dir "compile.out" and rout = Filename.concat dir "run.out" in
    let code =
      Sys.command
        (Printf.sprintf "MARCH_LIB_PATH=%s %s --compile --opt 0 -o %s %s >%s 2>&1"
           (Filename.quote (String.concat ":" lib)) (Filename.quote Sys.executable_name)
           (Filename.quote exe) (Filename.quote entry) (Filename.quote cout))
    in
    if code <> 0 then begin
      let out = read cout in
      prerr_endline "lemma-test: the compiled harness did not compile:";
      List.iter (fun l -> if l <> "" then prerr_endline ("lemma-test:   " ^ l)) (String.split_on_char '\n' out);
      `Compile_failed out
    end
    else
      let rc = Sys.command (Printf.sprintf "%s >%s 2>&1" (Filename.quote exe) (Filename.quote rout)) in
      `Ran (rc, read rout)
  in
  let lines, red = March_refinecheck.Lemma_test.run ~filename ~entry_mod ~compile_run () in
  List.iter prerr_endline lines;
  if red then exit 1

(* --refine-audit: every declared refinement occurrence
   ([March_refinecheck.Refine_audit.sites]), classified
   ([March_refinecheck.Refine_audit.classify]) against what the checker
   itself actually does with it. [Refine_check.check_module]'s [?audit]
   computes this list itself (calling [Refine_audit] directly; no cycle,
   since [Refine_audit] does not depend on [Refine_check] -- see
   [Refine_encode.ty_has_refinement]'s own comment) and hands it to whatever
   sink function the caller passed, exactly once, synchronously. No global
   ref: each call site below declares its OWN local ref, passes a closure
   that fills it as [~audit], and reads it back immediately after
   [check_module] returns -- an ordinary out-parameter, not persistent
   state. Each call site also passes [~pre_desugar_decls:module_ast.mod_decls]
   (the entry file's own decls before [Desugar.desugar_module] ran), so a
   multi-head function's dropped parameter refinement or a default-argument
   function's relocated one is reported [Unenforced] instead of being
   invisible or falsely [Enforced] -- see [Refine_check.check_module]'s own
   comment and [Refine_audit.desugar_dropped]. This covers only the entry
   file and its resolved imports, not the shipped stdlib: the corpus sweep
   already established the stdlib contains neither shape today. *)
let print_refine_audit ~filename ~user_files
    (classified_sites : (March_refinecheck.Refine_audit.site * March_refinecheck.Refine_audit.disposition) list) =
  let module RA = March_refinecheck.Refine_audit in
  let is_user_span (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || f = "" || f = "<unknown>" || List.mem f user_files
  in
  (* [origin], not [position]: [origin] is the declaration-level label
     (always carries the name of the enclosing function, field, sig entry,
     ...) the traversal started this type's walk from, held fixed
     regardless of nesting; [position] is overwritten to a bare structural
     tag ([Type_arg], [Arrow_domain], [Arrow_codomain]) once the traversal
     descends past the outermost type form -- which is the common shape for
     an [Unenforced] verdict (rule 2 in [Refine_audit.classify] fires on
     [nesting = Nested]). Printing [position] there would read
     "an arrow codomain: ..." with no way to tell which function; [origin]
     is what makes the line actionable. The structural detail is not lost:
     [classify]'s own [Unenforced] reason string already names [Type_arg] /
     [Arrow_domain] / [Arrow_codomain] specifically when [position] was
     relabelled (see [nested_reason] in refine_audit.ml). *)
  let string_of_origin = function
    | RA.Param (n, i) -> Printf.sprintf "param `%s` #%d" n i
    | RA.Return n -> Printf.sprintf "return of `%s`" n
    | RA.Let_annot n -> Printf.sprintf "let `%s`" n
    | RA.Field (t, f) -> Printf.sprintf "field `%s.%s`" t f
    | RA.Variant_arg (t, v, i) -> Printf.sprintf "variant `%s.%s` arg #%d" t v i
    | RA.Impl_ty n -> Printf.sprintf "impl of `%s`" n
    | RA.Type_arg -> "a type-constructor argument"
    | RA.Arrow_domain -> "an arrow domain"
    | RA.Arrow_codomain -> "an arrow codomain"
    | RA.Lambda_param i -> Printf.sprintf "lambda param #%d" i
    | RA.Expr_annot -> "an expression annotation"
    | RA.Sig_fn n -> Printf.sprintf "sig `%s`" n
    | RA.Extern_fn n -> Printf.sprintf "extern `%s`" n
    | RA.Iface_method n -> Printf.sprintf "interface method `%s`" n
    | RA.Actor_handler_param (n, i) -> Printf.sprintf "actor handler `%s` param #%d" n i
  in
  let bucket_counts sites =
    List.fold_left
      (fun (e, w, u) (_, (d : RA.disposition)) ->
        match d with
        | RA.Enforced -> (e + 1, w, u)
        | RA.Inert_warned _ -> (e, w + 1, u)
        | RA.Unenforced _ -> (e, w, u + 1))
      (0, 0, 0) sites
  in
  let print_summary label sites =
    let enforced, inert, unenforced = bucket_counts sites in
    Printf.eprintf "coverage audit (%s): %d enforced, %d inert (warned), %d unenforced\n"
      label enforced inert unenforced
  in
  let all_sites = classified_sites in
  let user_sites, stdlib_sites =
    List.partition (fun ((s : RA.site), _) -> is_user_span s.RA.span) all_sites
  in
  (* One line per [Unenforced] site, in BOTH slices, kept visually separate
     by prefix so a reader can tell which slice a line came from without
     cross-referencing the summaries: `coverage audit:` for user code,
     `coverage audit (stdlib):` for the stdlib. Originally (Task 3) this
     printed user code only, on the theory that the stdlib side, having far
     more declared refinements than a user's own module, would bury the
     lines a user can act on. Fix loop 1 (task-3-review.md finding 4)
     corrected that: today every stdlib site happens to classify Enforced
     (0 of 63), so the theory was never tested, but a FUTURE stdlib site
     that regresses to Unenforced must produce a line naming it, not just a
     count that silently moves in the "user + stdlib" summary below -- the
     exact blind spot Task 4's committed baseline and CI ratchet would
     otherwise inherit. *)
  let print_unenforced_lines prefix sites =
    List.iter
      (fun ((s : RA.site), (d : RA.disposition)) ->
        match d with
        | RA.Unenforced reason ->
          Printf.eprintf "coverage audit%s: %s:%d:%d: %s: %s: %s
"
            prefix s.RA.span.March_ast.Ast.file s.RA.span.March_ast.Ast.start_line
            s.RA.span.March_ast.Ast.start_col (string_of_origin s.RA.origin)
            s.RA.predicate reason
        | RA.Enforced | RA.Inert_warned _ -> ())
      sites
  in
  print_unenforced_lines "" user_sites;
  print_summary "user code" user_sites;
  print_unenforced_lines " (stdlib)" stdlib_sites;
  print_summary "user + stdlib" all_sites

let refine_suggest_active () =
  !refine_suggest_target <> None || !refine_suggest_all
  || !refine_suggest_post <> None || !refine_suggest_post_all
  || !refine_infer || !refine_infer_json || !refine_infer_apply || !refine_infer_diff

(* Whether the refinement checker's final walk may leave out the stdlib's
   bodies ([Refine_check.check_module]'s [?skip_stdlib_bodies]), and which
   files: the stdlib's, never the entry file (exactly the files whose
   diagnostics [user_diag_file] hides).  Leaving them out is invisible only
   where nothing reads what the stdlib walk itself produced, so it is OFF
   under:
   - every flag whose output reads the obligation ledger, the per-site
     verdicts or the lemma tables, or that re-runs the checker: the
     reports, audits, suggestion and inference flags, --reflect-deps (it
     prints the reflection frontier, which stdlib proofs add to),
     --emit-lemma-manifest, --lemma-test, --law-coverage, --guarantees,
     --validate-projections, --check-migration;
   - a hot-reload build: a slot hash folds in the logic hash of every
     reflected function some proof of the build unfolded
     ([Reflect_state.used_logic_hash_of_name] over [check_frontier]), and
     stdlib proofs unfold stdlib functions;
   - the refinement debug switches that log every query or stage
     (MARCH_REFINE_Z3_LOG, MARCH_REFINE_Z3_ERRORS, MARCH_REFLECT_DEBUG,
     MARCH_WITNESS_DEBUG);
   - a z3 that is missing, broken or not the pinned version: [report_z3]
     then warns only if some query reached the solver, and a stdlib query
     may be the only one that did.
   One difference remains and is accepted: when z3 dies or hangs mid-run,
   [report_z3]'s "N of M queries got no answer" counts only the queries
   this run asked, and the stdlib bodies left out ask none.  See
   specs/progress/2026-11-29-refine-skip-stdlib-bodies.md. *)
let refine_skip_stdlib_bodies ~filename : (string -> bool) option =
  let walk_on =
    refine_suggest_active () || !refine_report || !refine_report_sites || !refine_report_sites_all
    || !refine_audit || !termination_report || !reflect_report || !reflect_deps || !reflect_parity
    || !emit_lemma_manifest || !lemma_test || !law_coverage || !guarantees || !validate_projections
    || !refine_infer_stdlib || !refine_infer_modules <> [] || !check_migration
    || !hot_reload_prefix <> None
    || List.exists (fun v -> Sys.getenv_opt v <> None)
         [ "MARCH_REFINE_Z3_LOG"; "MARCH_REFINE_Z3_ERRORS"; "MARCH_REFLECT_DEBUG"; "MARCH_WITNESS_DEBUG" ]
    || (match March_refine.Solver.health () with March_refine.Solver.Healthy _ -> false | _ -> true)
  in
  if walk_on then None
  else Some (fun f -> f <> filename && March_typecheck.Typecheck_builtins.file_is_stdlib f)

let json_escape s =
  let b = Buffer.create (String.length s + 8) in
  String.iter
    (fun c ->
      match c with
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | c when Char.code c < 0x20 ->
        Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

(* ── `--refine-infer-apply` / `--refine-infer-diff` (design §4.3) ─────────
   Edits go through March_refactor.Refine_edit (shared with forge and the LSP).
   After writing, the program is re-checked and must report exactly the
   predicted user-code ledger; otherwise every edit is reverted and the
   command exits 3 — a mismatch is a tool bug, never the user's to reconcile. *)
let infer_edit (src : string) (p : March_refinecheck.Refine_infer.proposal) : string option =
  let module IS = March_refinecheck.Infer_slot in
  let module RE = March_refactor.Refine_edit in
  let fd = p.March_refinecheck.Refine_infer.slot.IS.fd in
  let fn = fd.March_ast.Ast.fn_name.March_ast.Ast.txt in
  let line = fd.March_ast.Ast.fn_name.March_ast.Ast.span.March_ast.Ast.start_line in
  let ann = p.March_refinecheck.Refine_infer.annotation in
  let slot = p.March_refinecheck.Refine_infer.slot in
  if List.mem IS.K6 slot.IS.kinds then
    (* "callback / return" *)
    match Str.bounded_split (Str.regexp_string " / ") ann 2 with
    | [ cb; ret ] -> (
      match slot.IS.path with
      | IS.Param x -> Option.bind (RE.splice ~src ~line ~fn ~param:x ~annotation:cb) (fun src -> RE.splice_return ~src ~line ~fn ~annotation:ret)
      | _ -> None)
    | _ -> None
  else
    match p.March_refinecheck.Refine_infer.joint_param, slot.IS.path with
    | Some x, IS.Return ->
      (* A joint relational proposal: the parameter and the return. *)
      Option.bind (RE.splice ~src ~line ~fn ~param:x ~annotation:ann) (fun src -> RE.splice_return ~src ~line ~fn ~annotation:ann)
    | _ ->
    match slot.IS.path with
    | IS.Lambda_param { line; col; param } -> RE.splice_lambda_param ~src ~line ~col ~param ~annotation:ann
    | path -> (
      match IS.root path with
      | IS.Param x -> RE.splice ~src ~line ~fn ~param:x ~annotation:ann
      | IS.Return -> RE.splice_return ~src ~line ~fn ~annotation:ann
      | _ -> None)

let print_region_diff file (a : string) (b : string) =
  let la = Array.of_list (String.split_on_char '\n' a) and lb = Array.of_list (String.split_on_char '\n' b) in
  let na = Array.length la and nb = Array.length lb in
  let pre = ref 0 in
  while !pre < na && !pre < nb && la.(!pre) = lb.(!pre) do incr pre done;
  let suf = ref 0 in
  while !suf < na - !pre && !suf < nb - !pre && la.(na - 1 - !suf) = lb.(nb - 1 - !suf) do incr suf done;
  Printf.printf "--- %s\n+++ %s\n@@ line %d @@\n" file file (!pre + 1);
  for i = !pre to na - 1 - !suf do Printf.printf "-%s\n" la.(i) done;
  for i = !pre to nb - 1 - !suf do Printf.printf "+%s\n" lb.(i) done

(* A proposal's edit as ONE minimal byte range of the ORIGINAL file
   (common prefix/suffix of [src] and the spliced text).  Every edit is
   computed against the original, never against a buffer an earlier edit
   changed: a splice locates its function by line, and an earlier edit that
   joins two lines would send the later search to the wrong definition.  It
   is also what a WorkspaceEdit (the JSON `edit`, the LSP) requires. *)
let infer_edit_range (src : string) (p : March_refinecheck.Refine_infer.proposal) : (int * int * string) option =
  match infer_edit src p with
  | None -> None
  | Some dst ->
    let la = String.length src and lb = String.length dst in
    let pre = ref 0 in
    while !pre < la && !pre < lb && src.[!pre] = dst.[!pre] do incr pre done;
    let suf = ref 0 in
    while !suf < la - !pre && !suf < lb - !pre && src.[la - 1 - !suf] = dst.[lb - 1 - !suf] do incr suf done;
    Some (!pre, la - !suf, String.sub dst !pre (lb - !suf - !pre))

(* A metric proposal's edit (termination phase 5): `@[decreases(e)] ` before
   the declaration's `fn` keyword, on its own line, as an insertion range of
   the ORIGINAL file. *)
let decreases_edit_range (src : string) (d : March_refinecheck.Refine_infer.dproposal) : (int * int * string) option =
  let module RI = March_refinecheck.Refine_infer in
  let sp = d.RI.d_span in
  let name =
    match String.rindex_opt d.RI.d_fn '.' with
    | Some i -> String.sub d.RI.d_fn (i + 1) (String.length d.RI.d_fn - i - 1)
    | None -> d.RI.d_fn
  in
  March_refactor.Refine_edit.insert_fn_attribute ~src ~line:sp.March_ast.Ast.start_line
    ~col:sp.March_ast.Ast.start_col ~fn:name ~attr:(RI.attr_text d)

let proposal_file (p : March_refinecheck.Refine_infer.proposal) =
  p.March_refinecheck.Refine_infer.slot.March_refinecheck.Infer_slot.fd.March_ast.Ast.fn_name.March_ast.Ast.span.March_ast.Ast.file

let read_file_opt f = match In_channel.with_open_bin f In_channel.input_all with s -> Some s | exception _ -> None

(* Under --refine-infer-apply/-diff, which proposals will actually be written
   (handed to Refine_infer.run so the prediction covers exactly those): not an
   external-callers precondition without --apply-public, and not one whose
   edit cannot be made textually or overlaps an edit already accepted. *)
let infer_applicable (p : March_refinecheck.Refine_infer.proposal)
    ~(accepted : March_refinecheck.Refine_infer.proposal list) : string option =
  let module RI = March_refinecheck.Refine_infer in
  if p.RI.external_callers && not !apply_public then Some "external-callers"
  (* The stdlib is written only with --refine-infer-stdlib (design §4.3):
     --refine-infer-module can make a stdlib function a target, never a file
     to write. *)
  else if (not !refine_infer_stdlib)
          && List.mem (proposal_file p) !March_refinecheck.Refine_check.stdlib_source_files
  then Some "stdlib-needs-refine-infer-stdlib"
  else
    let file = proposal_file p in
    match read_file_opt file with
    | None -> Some "apply-by-hand"
    | Some src -> (
      match infer_edit_range src p with
      | None -> Some "apply-by-hand"
      | Some (a, b, _) ->
        let overlaps (q : RI.proposal) =
          proposal_file q = file
          && (match infer_edit_range src q with Some (c, d, _) -> a < d && c < b || (a = c && b = d) | None -> false)
        in
        if List.exists overlaps accepted then Some "apply-by-hand" else None)

(* The insertion `--refine-infer-apply` makes for a lemma call (reflection
   phase 7): the call on its own line before its statement. *)
let lemma_edit_range src (l : March_refinecheck.Refine_infer.lproposal) =
  let module RI = March_refinecheck.Refine_infer in
  March_refactor.Refine_edit.insert_statement ~src ~line:l.RI.lp_stmt.March_ast.Ast.start_line
    ~col:l.RI.lp_stmt.March_ast.Ast.start_col ~stmt:l.RI.lp_call

let apply_refine_infer ~filename (r : March_refinecheck.Refine_infer.result) =
  let module RI = March_refinecheck.Refine_infer in
  let module IS = March_refinecheck.Infer_slot in
  let read f = In_channel.with_open_bin f In_channel.input_all in
  let write f s = Out_channel.with_open_bin f (fun oc -> output_string oc s) in
  List.iter
    (fun ((s : IS.slot), pred, (rf : March_refinecheck.Precond_infer.refusal)) ->
      match rf.March_refinecheck.Precond_infer.rf_reason with
      | "external-callers" -> Printf.printf "  %s: not applied (external callers; pass --apply-public)\n" s.IS.fn
      | "apply-by-hand" -> Printf.printf "  %s: apply by hand (%s)\n" s.IS.fn pred
      | _ -> ())
    r.RI.refused;
  (* Every proposal [run] kept is one [infer_applicable] accepted. *)
  let by_file = Hashtbl.create 4 in
  List.iter
    (fun (p : RI.proposal) ->
      let file = proposal_file p in
      match read_file_opt file with
      | None -> ()
      | Some src ->
        (match infer_edit_range src p with
         | Some e -> Hashtbl.replace by_file file (src, e :: (match Hashtbl.find_opt by_file file with Some (_, es) -> es | None -> []))
         | None -> ()))
    r.RI.proposals;
  List.iter
    (fun (d : RI.dproposal) ->
      if d.RI.d_apply = None then begin
        let file = d.RI.d_span.March_ast.Ast.file in
        match read_file_opt file with
        | None -> ()
        | Some src -> (
          match decreases_edit_range src d with
          | Some e ->
            Hashtbl.replace by_file file (src, e :: (match Hashtbl.find_opt by_file file with Some (_, es) -> es | None -> []))
          | None -> ())
      end)
    r.RI.decreases;
  List.iter
    (fun (l : RI.lproposal) ->
      if l.RI.lp_apply = None then begin
        let file = l.RI.lp_stmt.March_ast.Ast.file in
        match read_file_opt file with
        | None -> ()
        | Some src -> (
          match lemma_edit_range src l with
          | Some e ->
            Hashtbl.replace by_file file (src, e :: (match Hashtbl.find_opt by_file file with Some (_, es) -> es | None -> []))
          | None -> ())
      end)
    r.RI.lemma_calls;
  let changed =
    Hashtbl.fold
      (fun f (src, es) acc ->
        let es = List.sort (fun (a, _, _) (b, _, _) -> compare b a) es in
        let dst =
          List.fold_left
            (fun s (a, b, t) -> String.sub s 0 a ^ t ^ String.sub s b (String.length s - b))
            src es
        in
        if dst <> src then (f, src, dst) :: acc else acc)
      by_file []
    |> List.sort compare
  in
  let applied =
    List.length r.RI.proposals + List.length (List.filter (fun (d : RI.dproposal) -> d.RI.d_apply = None) r.RI.decreases)
    + List.length (List.filter (fun (l : RI.lproposal) -> l.RI.lp_apply = None) r.RI.lemma_calls)
  in
  if !refine_infer_diff then List.iter (fun (f, a, b) -> print_region_diff f a b) changed;
  if !refine_infer_apply && changed <> [] then begin
    List.iter (fun (f, _, s) -> write f s) changed;
    let pred_sk, pred_vi = r.RI.after_counts in
    let pred_sk = if Sys.getenv_opt "MARCH_INFER_CORRUPT_PREDICTION" <> None then pred_sk + 1 else pred_sk in
    let out = Filename.temp_file "refine-infer" ".txt" in
    let code =
      Sys.command
        (Printf.sprintf "%s --check --refine-report %s > %s 2>&1" (Filename.quote Sys.executable_name)
           (Filename.quote filename) (Filename.quote out))
    in
    let rep = read out in
    Sys.remove out;
    let re = Str.regexp "refinement obligations (user code): [0-9]+ proved, \\([0-9]+\\) violated, [0-9]+ trusted, \\([0-9]+\\) skipped" in
    let actual =
      match Str.search_forward re rep 0 with
      | exception Not_found -> None
      | _ -> Some (int_of_string (Str.matched_group 2 rep), int_of_string (Str.matched_group 1 rep))
    in
    if code = 2 || actual <> Some (pred_sk, pred_vi) then begin
      List.iter (fun (f, orig, _) -> write f orig) changed;
      Printf.eprintf
        "--refine-infer: the re-check did not match the prediction (predicted %d skipped / %d violated, got %s); every edit was reverted. This is a bug in --refine-infer.\n"
        pred_sk pred_vi
        (match actual with Some (s, v) -> Printf.sprintf "%d skipped / %d violated" s v | None -> "no report");
      exit 3
    end;
    Printf.printf "applied %d proposal(s) to %d file(s); the re-check matches the prediction\n" applied (List.length changed)
  end

let print_refine_infer ~filename ~user_files desugared =
  let module RI = March_refinecheck.Refine_infer in
  let module IS = March_refinecheck.Infer_slot in
  let module IJ = March_refinecheck.Infer_json in
  let is_user (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || List.mem f user_files
  in
  let kinds =
    match !refine_infer_kinds with
    | None -> RI.all_kinds
    | Some ks ->
      List.filter_map
        (fun k -> List.find_opt (fun x -> IS.kind_name x = String.trim k) RI.all_kinds)
        (String.split_on_char ',' ks)
  in
  (* `decreases` names the termination metrics of phase 5 among the kinds. *)
  let decreases =
    match !refine_infer_kinds with
    | None -> true
    | Some ks -> List.exists (fun k -> String.trim k = "decreases") (String.split_on_char ',' ks)
  in
  let applicable_decreases (d : RI.dproposal) =
    match read_file_opt d.RI.d_span.March_ast.Ast.file with
    | None -> Some "apply-by-hand"
    | Some src -> ( match decreases_edit_range src d with Some _ -> None | None -> Some "apply-by-hand")
  in
  (* `lemma` names the lemma calls of reflection phase 7 among the kinds. *)
  let lemmas =
    match !refine_infer_kinds with
    | None -> true
    | Some ks -> List.exists (fun k -> String.trim k = "lemma") (String.split_on_char ',' ks)
  in
  let applicable_lemmas (l : RI.lproposal) =
    match read_file_opt l.RI.lp_stmt.March_ast.Ast.file with
    | None -> Some "apply-by-hand"
    | Some src -> ( match lemma_edit_range src l with Some _ -> None | None -> Some "apply-by-hand")
  in
  let r =
    RI.run ~root:(Sys.getcwd ()) ~kinds ~budget:!refine_infer_budget
      ~allow_caller_violations:!allow_caller_violations ~stdlib:!refine_infer_stdlib ~decreases
      ~modules:!refine_infer_modules ~progress:(!refine_infer_stdlib || !refine_infer_modules <> [])
      ?applicable:(if !refine_infer_apply || !refine_infer_diff then Some infer_applicable else None)
      ~applicable_decreases ~lemmas ~applicable_lemmas ~is_user desugared
  in
  (* JSON `edit`: the same splice `--refine-infer-apply` performs, as the
     minimal byte range against the ORIGINAL file (so every edit is
     independent of the others, as a WorkspaceEdit requires). *)
  let edit_of (p : RI.proposal) =
    let file = proposal_file p in
    match read_file_opt file with
    | None -> None
    | Some src -> Option.map (fun (a, b, t) -> (file, a, b, t)) (infer_edit_range src p)
  in
  let dedit_of (d : RI.dproposal) =
    if d.RI.d_apply <> None then None
    else
      let file = d.RI.d_span.March_ast.Ast.file in
      match read_file_opt file with
      | None -> None
      | Some src -> Option.map (fun (a, b, t) -> (file, a, b, t)) (decreases_edit_range src d)
  in
  let ledit_of (l : RI.lproposal) =
    if l.RI.lp_apply <> None then None
    else
      let file = l.RI.lp_stmt.March_ast.Ast.file in
      match read_file_opt file with
      | None -> None
      | Some src -> Option.map (fun (a, b, t) -> (file, a, b, t)) (lemma_edit_range src l)
  in
  if !refine_infer_json then print_endline (IJ.to_string ~edit_of ~dedit_of ~ledit_of r)
  else begin
    let skips snap = List.length (List.filter (fun (_, v) -> match v with March_refinecheck.Obligation.Skipped _ -> true | _ -> false) snap) in
    Printf.printf "inferred refinements: %d proposed, %d refused; user skips %d -> %d (%d probes, %d rounds)\n"
      (List.length r.RI.proposals) (List.length r.RI.refused) (skips r.RI.before) (skips r.RI.after) r.RI.probes r.RI.rounds;
    List.iter
      (fun (p : RI.proposal) ->
        let sp = p.RI.slot.IS.fd.March_ast.Ast.fn_name.March_ast.Ast.span in
        Printf.printf "  %s (%s:%d)  %s : %s  [%s, closes %d]%s\n" p.RI.slot.IS.fn sp.March_ast.Ast.file
          sp.March_ast.Ast.start_line (IJ.path_text p.RI.slot.IS.path) p.RI.annotation (IJ.kind_text p.RI.slot)
          (List.length p.RI.closes)
          ((match p.RI.joint_param with Some x -> Printf.sprintf "  (with parameter %s)" x | None -> "")
           ^ if p.RI.external_callers && not !apply_public then "  (external callers: not applied without --apply-public)" else ""))
      r.RI.proposals;
    List.iter
      (fun ((s : IS.slot), pred, (rf : March_refinecheck.Precond_infer.refusal)) ->
        Printf.printf "  %s: refused (%s) %s : %s%s\n" s.IS.fn rf.March_refinecheck.Precond_infer.rf_reason
          (IJ.path_text s.IS.path) pred
          (String.concat ""
             (List.map
                (fun (sp : March_ast.Ast.span) ->
                  Printf.sprintf "\n    would break the call at %s:%d:%d" sp.March_ast.Ast.file sp.March_ast.Ast.start_line sp.March_ast.Ast.start_col)
                rf.March_refinecheck.Precond_infer.rf_sites)))
      r.RI.refused;
    (* Of the rejections, only a vacuous branch is printed: the candidate
       looked like a proposal (admissible, satisfiable) and was not one. *)
    List.iter
      (fun ((s : IS.slot), pred, reason, detail) ->
        if reason = "vacuous-branch" then
          Printf.printf "  %s: rejected (%s) %s : %s\n    %s\n" s.IS.fn reason (IJ.path_text s.IS.path) pred detail)
      r.RI.rejected;
    List.iter (fun (fn, n) -> Printf.printf "  %s: %s\n" fn n) r.RI.notes;
    (* Termination phase 5 (§3.5): the metrics inferred for uncertified
       recursion, and the units none was found for. *)
    if r.RI.decreases <> [] || r.RI.decreases_none <> [] then begin
      let candidates n t =
        Printf.sprintf "%d of %d candidate%s checked%s" n t (if t = 1 then "" else "s")
          (if t > March_refinecheck.Refine_term.max_candidates then
             Printf.sprintf ": the cap of %d was reached" March_refinecheck.Refine_term.max_candidates
           else "")
      in
      Printf.printf "inferred metrics: %d proposed, %d not inferred\n" (List.length r.RI.decreases)
        (List.length r.RI.decreases_none);
      List.iter
        (fun (d : RI.dproposal) ->
          let sp = d.RI.d_span in
          Printf.printf "  %s (%s:%d)  %s  [termination, class %s, %s]%s\n" d.RI.d_fn sp.March_ast.Ast.file
            sp.March_ast.Ast.start_line (RI.attr_text d) d.RI.d_class (candidates d.RI.d_checked d.RI.d_total)
            (match d.RI.d_apply with
             | None -> ""
             | Some "local" ->
               (* Information, not an edit: no syntax puts an attribute on a
                  local `fn`, so there is nothing to apply, by hand or not. *)
               "  (not applied: a local `fn` cannot carry `@[decreases]`; this metric would \
                certify it)"
             | Some "written" -> "  (apply by hand: it replaces the `@[decreases]` written there)"
             | Some why -> Printf.sprintf "  (%s)" why))
        r.RI.decreases;
      List.iter
        (fun (n : RI.dnone) ->
          Printf.printf "  %s (%s:%d): no metric inferred, class %s (%s)\n" n.RI.n_fn n.RI.n_span.March_ast.Ast.file
            n.RI.n_span.March_ast.Ast.start_line n.RI.n_class (candidates n.RI.n_checked n.RI.n_total))
        r.RI.decreases_none
    end;
    (* Reflection phase 7: the lemma calls inferred for obligations stage 2
       stopped short of, and the obligations none was found for. *)
    if r.RI.lemma_calls <> [] || r.RI.lemma_none <> [] then begin
      let module Ob = March_refinecheck.Obligation in
      let candidates n t =
        Printf.sprintf "%d of %d candidate%s checked%s" n t (if t = 1 then "" else "s")
          (if t > RI.max_lemma_candidates then Printf.sprintf ": the cap of %d was reached" RI.max_lemma_candidates
           else "")
      in
      let what (o : Ob.t) =
        Printf.sprintf "%s `%s` on `%s`"
          (match o.Ob.kind with Ob.Postcondition -> "postcondition" | _ -> "precondition")
          o.Ob.predicate o.Ob.callee
      in
      Printf.printf "inferred lemma calls: %d proposed, %d not inferred\n" (List.length r.RI.lemma_calls)
        (List.length r.RI.lemma_none);
      List.iter
        (fun (l : RI.lproposal) ->
          let sp = l.RI.lp_stmt in
          Printf.printf "  %s (%s:%d)  %s  [closes the %s, %s]%s\n" l.RI.lp_fn sp.March_ast.Ast.file
            sp.March_ast.Ast.start_line l.RI.lp_call (what l.RI.lp_target)
            (candidates l.RI.lp_checked l.RI.lp_total)
            (match l.RI.lp_apply with
             | None -> ""
             | Some _ -> "  (apply by hand: the statement does not start its own line)"))
        r.RI.lemma_calls;
      List.iter
        (fun (n : RI.lnone) ->
          let sp = n.RI.ln_target.Ob.span in
          Printf.printf "  %s (%s:%d): no lemma call inferred for the %s (%s)\n" n.RI.ln_fn sp.March_ast.Ast.file
            sp.March_ast.Ast.start_line (what n.RI.ln_target) (candidates n.RI.ln_checked n.RI.ln_total);
          match n.RI.ln_skeleton with
          | None -> ()
          | Some (text, call) ->
            Printf.printf
              "    a lemma stating this would close it (checked; not applied, prove it first), called as `%s` before line %d:\n%s\n"
              call sp.March_ast.Ast.start_line
              (String.concat "\n" (List.map (fun l -> "      " ^ l) (String.split_on_char '\n' text))))
        r.RI.lemma_none
    end;
    (* `--refine-report --refine-infer` (design §4.5): the ledger as it will be
       once the proposals are applied, in the report's own words. *)
    if !refine_report then begin
      let sk, vi = r.RI.after_counts in
      Printf.printf "refinement obligations (user code, if applied): %d violated, %d skipped\n" vi sk;
      let before_sk = skips r.RI.before in
      let verified =
        match In_channel.with_open_bin filename In_channel.input_all with
        | exception _ -> false
        | src ->
          let n = String.length "cap verified" in
          let rec has i = i + n <= String.length src && (String.sub src i n = "cap verified" || has (i + 1)) in
          has 0
      in
      if verified then
        Printf.printf "  closes %d of %d `cap verified` error(s)\n" (max 0 (before_sk - sk)) before_sk
    end
  end;
  if !refine_infer_apply || !refine_infer_diff then apply_refine_infer ~filename r

let print_refine_suggestions ~filename ~user_files desugared =
  let module PI = March_refinecheck.Precond_infer in
  let is_user (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || List.mem f user_files
  in
  let root = Sys.getcwd () in
  let budget = !refine_suggest_budget in
  let results =
    if !refine_suggest_all then PI.suggest_all ~root ~budget ~is_user desugared
    else
      match !refine_suggest_target with
      | None -> []
      | Some target -> PI.suggest ~root ~budget ~is_user ~target desugared
  in
  if !refine_suggest_json then begin
    let sug_json (s : PI.suggestion) =
      Printf.sprintf
        {|{"param":"%s","base":"%s","predicate":"%s","discharged":%d,"annotation":"{%s | %s}"}|}
        (json_escape s.PI.sg_param) (json_escape s.PI.sg_base)
        (json_escape s.PI.sg_pred) s.PI.sg_discharged
        (json_escape s.PI.sg_base) (json_escape s.PI.sg_pred)
    in
    let one (r : PI.t) =
      Printf.sprintf
        {|{"fn":"%s","file":"%s","line":%d,"col":%d,"status":"%s","debt_before":%d,"debt_after":%d,"queries":%d,"suggestions":[%s]}|}
        (json_escape r.PI.rs_fn)
        (json_escape r.PI.rs_span.March_ast.Ast.file)
        r.PI.rs_span.March_ast.Ast.start_line
        r.PI.rs_span.March_ast.Ast.start_col
        (PI.status_name r.PI.rs_status)
        r.PI.rs_debt_before r.PI.rs_debt_after r.PI.rs_queries
        (String.concat "," (List.map sug_json r.PI.rs_suggestions))
    in
    Printf.printf "{\"suggestions\":[%s]}\n%!"
      (String.concat "," (List.map one results))
  end
  else begin
    (* Human form.  Only the CHANGED parameters are re-spelled: rendering a
       whole signature would need a full type printer whose only job is to be
       wrong about the one type it cannot spell. *)
    List.iter
      (fun (r : PI.t) ->
        match r.PI.rs_status with
        | PI.Not_found ->
          Printf.printf "no user function named `%s`\n" r.PI.rs_fn
        | PI.No_debt ->
          Printf.printf "%s: nothing to prove — every obligation in this body is already discharged\n"
            r.PI.rs_fn
        | PI.No_candidate ->
          Printf.printf
            "%s: %d unproven obligation(s), but no candidate refinement discharges any of them\n"
            r.PI.rs_fn r.PI.rs_debt_before
        | PI.Budget_exhausted ->
          Printf.printf
            "%s: search stopped at the probe budget with %d obligation(s) still unproven — \
             re-run with a larger --refine-suggest-budget\n"
            r.PI.rs_fn r.PI.rs_debt_after
        | PI.Refused rf ->
          Printf.printf "%s: refused (%s)%s\n" r.PI.rs_fn rf.PI.rf_reason
            (String.concat ""
               (List.map
                  (fun (sp : March_ast.Ast.span) ->
                    Printf.sprintf "\n    would break the call at %s:%d:%d" sp.March_ast.Ast.file
                      sp.March_ast.Ast.start_line sp.March_ast.Ast.start_col)
                  rf.PI.rf_sites))
        | PI.Solved | PI.Partial ->
          Printf.printf "%s (%s:%d)\n" r.PI.rs_fn
            r.PI.rs_span.March_ast.Ast.file r.PI.rs_span.March_ast.Ast.start_line;
          List.iter
            (fun (s : PI.suggestion) ->
              Printf.printf "    %s : %s  ->  %s : {%s | %s}\n" s.PI.sg_param
                s.PI.sg_base s.PI.sg_param s.PI.sg_base s.PI.sg_pred)
            r.PI.rs_suggestions;
          if r.PI.rs_status = PI.Solved then
            Printf.printf "  discharges all %d unproven obligation(s)\n"
              r.PI.rs_debt_before
          else
            Printf.printf "  discharges %d of %d; %d still unproven\n"
              (r.PI.rs_debt_before - r.PI.rs_debt_after)
              r.PI.rs_debt_before r.PI.rs_debt_after)
      results;
    if results = [] then Printf.printf "no suggestions\n"
  end

let print_refine_postconditions ~filename ~user_files desugared =
  let module PO = March_refinecheck.Postcond_infer in
  let is_user (span : March_ast.Ast.span) =
    let f = span.March_ast.Ast.file in
    f = filename || List.mem f user_files
  in
  let root = Sys.getcwd () in
  let budget = !refine_suggest_budget in
  let results =
    if !refine_suggest_post_all then PO.suggest_all ~root ~budget ~is_user desugared
    else
      match !refine_suggest_post with
      | None -> []
      | Some target -> PO.suggest ~root ~budget ~is_user ~target desugared
  in
  if !refine_suggest_json then begin
    let one (r : PO.t) =
      Printf.sprintf
        {|{"fn":"%s","file":"%s","line":%d,"col":%d,"status":"%s","base":"%s","predicate":"%s","annotation":"{%s | %s}","callers":%d,"debt_before":%d,"debt_after":%d,"queries":%d}|}
        (json_escape r.PO.rs_fn)
        (json_escape r.PO.rs_span.March_ast.Ast.file)
        r.PO.rs_span.March_ast.Ast.start_line
        r.PO.rs_span.March_ast.Ast.start_col
        (PO.status_name r.PO.rs_status)
        (json_escape r.PO.rs_base) (json_escape r.PO.rs_pred)
        (json_escape r.PO.rs_base) (json_escape r.PO.rs_pred)
        r.PO.rs_callers r.PO.rs_debt_before r.PO.rs_debt_after r.PO.rs_queries
    in
    Printf.printf "{\"postconditions\":[%s]}\n%!"
      (String.concat "," (List.map one results))
  end
  else begin
    List.iter
      (fun (r : PO.t) ->
        match r.PO.rs_status with
        | PO.Not_found -> Printf.printf "no user function named `%s`\n" r.PO.rs_fn
        | PO.No_return_type ->
          Printf.printf "%s: no declared return type to refine\n" r.PO.rs_fn
        | PO.Already_refined ->
          Printf.printf "%s: its return is already refined\n" r.PO.rs_fn
        | PO.No_callers ->
          Printf.printf
            "%s: nothing calls it here, so there is no obligation a postcondition could discharge\n"
            r.PO.rs_fn
        | PO.No_debt ->
          Printf.printf "%s: its callers have no unproven obligations\n" r.PO.rs_fn
        | PO.No_candidate ->
          Printf.printf
            "%s: %d unproven obligation(s) in %d caller(s), but no candidate postcondition is both provable and useful\n"
            r.PO.rs_fn r.PO.rs_debt_before r.PO.rs_callers
        | PO.Solved | PO.Partial ->
          Printf.printf "%s (%s:%d)\n" r.PO.rs_fn
            r.PO.rs_span.March_ast.Ast.file r.PO.rs_span.March_ast.Ast.start_line;
          Printf.printf "    returns %s  ->  returns {%s | %s}\n"
            r.PO.rs_base r.PO.rs_base r.PO.rs_pred;
          if r.PO.rs_status = PO.Solved then
            Printf.printf "  discharges all %d obligation(s) across %d caller(s)\n"
              r.PO.rs_debt_before r.PO.rs_callers
          else
            Printf.printf "  discharges %d of %d across %d caller(s); %d still unproven\n"
              (r.PO.rs_debt_before - r.PO.rs_debt_after) r.PO.rs_debt_before
              r.PO.rs_callers r.PO.rs_debt_after)
      results;
    if results = [] then Printf.printf "no postcondition suggestions\n"
  end

(* The entry file's nested modules, when the boundary prefix names the entry
   module itself (what forge passes: `--hot-reload <EntryModule>`).  Lowering
   strips the entry module's name from every declaration in that file, so a
   nested `mod Serve` is named `Serve.serve_one`, never
   `<Entry>.Serve.serve_one`, and `is_reloadable` alone would leave every
   nested module of the entry file OFF the boundary: in a single-file
   topology app only actor handlers (included unconditionally in
   llvm_toplevel's hr_names) could be hot-deployed, and a role body could
   not.  Filled after the entry file is parsed; carried as the config's
   `includes`. *)
let hr_entry_nested : string list ref = ref []
(* Whether the prefix names the entry module, which puts the entry file's own
   top-level fns on the boundary too (March_tir.Hot_reload.is_entry_file_slot;
   lowering records which bare names those are).  Set with [hr_entry_nested]. *)
let hr_entry_top_level = ref false
let hr_config () =
  Option.map (fun p ->
      let cfg = March_tir.Hot_reload.default_config p in
      { cfg with March_tir.Hot_reload.includes = !hr_entry_nested;
                 entry_top_level = !hr_entry_top_level })
    !hot_reload_prefix

(* Hot Code Reload: the slot ABI hash of every function with a type-signature
   hash in [type_sigs] (March_cas.Hash.hcr_sig_hash: the type signature plus
   each parameter's borrow mode from [borrow_map], the one Perceus placed RC
   against).  This, not the type-only hash, is what the baseline publishes
   and the .hcr_manifest's sig_hash column carries, so a patch whose body
   flips a parameter between borrowed and owned is a signature change to
   forge's gate.  Empty without --hot-reload: nothing else reads it, and no
   other build's IR changes.  Returns (abi hash, modes) per function. *)
let hr_abi_sigs ~(tir : March_tir.Tir.tir_module) ~(borrow_map : March_tir.Borrow.borrow_map)
    (type_sigs : (string, string) Hashtbl.t) : (string, string * string) Hashtbl.t =
  let t = Hashtbl.create (Hashtbl.length type_sigs) in
  let work_type_sigs = ref [] in
  if hr_config () <> None then
    Hashtbl.iter (fun name s ->
        if s <> "" then begin
          let s = if March_tir.Hot_reload.is_work_entry name then
              match List.find_opt (fun fd -> fd.March_tir.Tir.fn_name = name) tir.tm_fns with
              | Some fd -> Some (March_cas.Hash.work_entry_sig_hash ~type_defs:tir.tm_types fd ~sig_hash:s)
              (* The pre-opt hash map also contains unused generated fronts.
                 They have no emitted slot, and therefore no entry ABI. *)
              | None -> None
            else Some s in
          Option.iter (fun s ->
            if March_tir.Hot_reload.is_work_entry name then
              work_type_sigs := (name, s) :: !work_type_sigs;
            let modes = March_cas.Hash.modes_string borrow_map name in
            (* A reflected function whose body a proof of this build
               unfolded also covers its D17 logic hash in its slot hash
               (reflection §7.2, I9): a patch to that body is a slot change
               forge refuses (Cmd_deploy_hot.logic_changes).  One no proof
               used keeps the plain hash and may be hot-patched. *)
            let logic =
              Option.value ~default:"-"
                (March_refinecheck.Reflect_state.used_logic_hash_of_name name) in
            Hashtbl.replace t name (March_cas.Hash.hcr_slot_sig_hash ~sig_hash:s ~modes ~logic, modes)) s
        end)
      type_sigs;
  (* Manifest tsig and the published ABI must use the same type-only input,
     including captured layouts, so Forge can recognize borrow-only changes. *)
  List.iter (fun (name, s) -> Hashtbl.replace type_sigs name s) !work_type_sigs;
  t

(* Hot Code Reload: the type-signature hashes a hot-reload build publishes
   and lists in its manifest, from [sigs] (per-fn [Hash.hash_fn_def] sig
   hashes).  A signature can hold a residual type variable (a lifted lambda's
   parameter, drop glue for [List('a)]), whose name is a typechecker fresh-var
   id that moves when an unrelated function is added, so here each hash is
   recomputed with the variables numbered by first appearance
   ([Serialize.tvar_canon]).  A copy: [sigs] itself also feeds the RPC
   registry, whose hashes two nodes must agree on whether or not either was
   built with --hot-reload, so it keeps the raw form.  Without --hot-reload
   this returns [sigs] unchanged. *)
let hr_canon_type_sigs ~(pre_opt : March_tir.Tir.tir_module) (tir : March_tir.Tir.tir_module)
    (sigs : (string, string) Hashtbl.t) : (string, string) Hashtbl.t =
  if hr_config () = None then sigs
  else begin
    let fn_tbl = Hashtbl.create 1024 in
    let add (fd : March_tir.Tir.fn_def) = Hashtbl.replace fn_tbl fd.March_tir.Tir.fn_name fd in
    List.iter add pre_opt.March_tir.Tir.tm_fns;
    List.iter add tir.March_tir.Tir.tm_fns;
    let t = Hashtbl.copy sigs in
    Hashtbl.iter (fun name _ ->
        match Hashtbl.find_opt fn_tbl name with
        | Some fd ->
          Hashtbl.replace t name
            (March_cas.Blake3.hash (March_cas.Serialize.serialize_fn_sig ~canon_tvars:true fd))
        | None -> ())
      sigs;
    t
  end

(* [hr_abi_sigs] rewrites a work entry's type signature in the table it is
   given, and emission reads work-entry signatures from the RPC table: carry
   those rewrites over from the hot-reload copy ([hr_canon_type_sigs]). *)
let hr_sync_work_sigs ~(from : (string, string) Hashtbl.t) (sigs : (string, string) Hashtbl.t) : unit =
  if from != sigs then
    Hashtbl.iter (fun name s ->
        if March_tir.Hot_reload.is_work_entry name then Hashtbl.replace sigs name s)
      from

let hr_sig_table (abi : (string, string * string) Hashtbl.t) : (string, string) Hashtbl.t =
  let t = Hashtbl.create (Hashtbl.length abi) in
  Hashtbl.iter (fun n (h, _) -> Hashtbl.replace t n h) abi;
  t

(* Hot Code Reload: turn [hr_impl_hashes] (per-fn, non-transitive CAS hashes
   of [tir] and [pre_opt]) into the reload identities the baseline publishes
   and the .hcr_manifest lists.  Both the --compile and the --emit-llvm path
   call this, so the hashes an .ll carries are the ones a build publishes.

   1. Every fn's own hash is CANONICAL: the CAS serializer's encoding of
      the definition, which alpha-normalises every local binder (`$t12`,
      the inliner's `_i<n>`, case-arm vars) by order of first appearance,
      over symbol names that are structural since B1
      (specs/plans/incremental-codegen-cas-plan.md §14: `$lam0_Mod_f$apply$0_Mod_f`,
      `$jp2_Mod_f`, `$fused_mf_Mod_f_0`, and drop glue's `__drop$List_V0`),
      plus the one raw id that remains, a residual type variable's name,
      renamed below.  Before B1 those symbols came from
      global counters (`$lam39788$apply$4781`), so a one-token edit anywhere
      renumbered every later one, and hashing them flagged every function that
      merely REFERENCES a lambda as changed (`Front.start`, `main`;
      specs/progress/2026-10-01-hcr-topology-app-functions-no-dispatch-slots.md):
      an unslotted `main` "changing" made `forge deploy` plan a restart for
      any edit.  A regex over the pretty-printed text renumbered them by first
      appearance as a stopgap; nothing counter-shaped reaches a symbol now.  A renumbering of
      a local is invisible; a real change (a literal, a call, a type) is not.

   2. A slot's identity folds in the bare-named helpers only it reaches
      (2026-09-25).  Lowering lifts every lambda a function builds into a
      separate bare-named function (`$lam<n>$apply$<k>`, join points), and
      the own hash is deliberately non-transitive (a leaf change must not
      flag the whole caller chain up to `main`), so a change INSIDE a lambda,
      which is where every session body lives, left the slot's hash untouched
      and `forge deploy hot` answered "no changes" for it.  An unslotted bare
      fn reaches a running program only through the activation of a slot that
      calls it, so fold their hashes in, transitively, stopping at other slots
      and cycles.  A stdlib actor's glue is bare too but the stdlib's, and is
      not folded.  Each root is folded with its own visited set, so the
      result does not depend on the order roots are processed. *)
let hr_slot_hashes ~(cfg : March_tir.Hot_reload.config)
    ~(pre_opt : March_tir.Tir.tir_module) (tir : March_tir.Tir.tir_module)
    (hr_impl_hashes : (string, string) Hashtbl.t) : unit =
  let module HR = March_tir.Hot_reload in
  let fn_tbl = Hashtbl.create 1024 in
  List.iter (fun (fd : March_tir.Tir.fn_def) -> Hashtbl.replace fn_tbl fd.March_tir.Tir.fn_name fd) tir.March_tir.Tir.tm_fns;
  let all_names = Hashtbl.fold (fun n _ acc -> n :: acc) fn_tbl [] in
  let known = March_cas.Scc.known_of_names all_names in
  (* The CAS serializer alpha-normalises every binder (parameters, lets,
     case arms, local temps), and every symbol a body names is structural
     since B1 (specs/plans/incremental-codegen-cas-plan.md §14), so the
     per-fn hash needs no further canonicalisation.  A regex that renumbered
     every `$<stem><digits>` token in the pretty-printed text used to stand
     in for both; nothing counter-shaped is left for it to find. *)
  let canon (fd : March_tir.Tir.fn_def) =
    (* One thing the serializer would write raw: a residual type variable's
       name (`'_53109`), which is a typechecker fresh-var id and so depends on
       how much was inferred before.  [~canon_tvars] makes the serializer
       number them by first appearance.  (Until 2026-12-13 the renaming was
       computed from the pretty-printed definition, which does not show every
       type the serializer writes, so some ids still reached the hash:
       specs/progress/2026-12-07-hcr-impl-hash-churn-on-added-function.md.)
       Drop glue for a type with a residual variable is named by the
       variable's position ([__drop$List_V0], [Drop.mangle]), so it needs no
       renaming here.

       The other is a source position: `__panic_site(file, line, col, end)`
       before each `panic`/`todo`/`unreachable`.  [~canon_sites] writes the
       numbers as 0, so a function that only moved down its file because
       something was added above it keeps its hash.  The cost: a function
       that is not redeployed reports the line it had when it was last
       built (docs/hot-code-reload.md, limitations). *)
    March_cas.Blake3.hash_string
      (Bytes.to_string
         (March_cas.Serialize.serialize_fn_def ~canon_tvars:true ~canon_sites:true fd)) in
  let own = Hashtbl.create 1024 in
  let own_of n fd =
    match Hashtbl.find_opt own n with
    | Some h -> h
    | None -> let h = canon fd in Hashtbl.replace own n h; h in
  let is_slot = HR.is_slot_fn cfg in
  let rec fold_deps visiting fd =
    March_cas.Scc.deps_of known fd
    |> List.filter (fun c ->
         not (List.mem c visiting)
         && String.equal (HR.module_of_name c) ""
         && not (is_slot c)
         && not (HR.is_stdlib_actor_fn c))
    |> List.filter_map (fun c ->
         match Hashtbl.find_opt fn_tbl c with
         | Some cfd ->
           let sub = fold_deps (c :: visiting) cfd in
           Some (March_cas.Blake3.hash_string (String.concat "" (own_of c cfd :: sub)))
         | None -> None)
    |> List.sort String.compare in
  (* An fn the optimizer removed keeps a manifest line from its pre-opt
     definition (bin/main.ml's pass 2 above): canonical too. *)
  List.iter (fun (fd : March_tir.Tir.fn_def) ->
      let n = fd.March_tir.Tir.fn_name in
      if not (Hashtbl.mem fn_tbl n) && Hashtbl.mem hr_impl_hashes n then
        Hashtbl.replace hr_impl_hashes n (canon fd))
    pre_opt.March_tir.Tir.tm_fns;
  List.iter (fun n ->
      if Hashtbl.mem hr_impl_hashes n then begin
        let fd = Hashtbl.find fn_tbl n in
        let h = own_of n fd in
        Hashtbl.replace hr_impl_hashes n
          (if is_slot n then
             match fold_deps [ n ] fd with
             | [] -> h
             | dh -> March_cas.Blake3.hash_string (String.concat "" (h :: dh))
           else h)
      end)
    all_names
(* R10: keep each boundary function's source text under its reload identity
   ([hr_impl_hashes], after [hr_slot_hashes]) in the CAS, for the node's
   WHICH / SOURCE verbs and `forge deploy hot`'s upload.  The text is the
   declaration's, from where it starts to where the next one does (the same
   regions the shell's identity table hashes), found by the function's
   provenance span.  A function with no span of its own (derived, lifted),
   or whose text is over the store's limit, simply has no source. *)
let hr_store_sources ~(cfg : March_tir.Hot_reload.config) ~(store : March_cas.Cas.t)
    ~(decls : March_ast.Ast.decl list) (hr_impl_hashes : (string, string) Hashtbl.t) : unit =
  let module SI = March_jit.Shell_ident in
  let regions = lazy (snd (SI.of_decls decls)) in
  let ends_with s sfx =
    let n = String.length s and k = String.length sfx in
    n >= k && String.sub s (n - k) k = sfx in
  (* An actor's dispatch fn has no span of its own: its source is the actor
     declaration (its handlers), found by name when exactly one actor has it. *)
  let actor_region n =
    let sfx = "_dispatch" in
    if not (ends_with n sfx) then None
    else
      let actor = String.sub n 0 (String.length n - String.length sfx) in
      match List.filter (fun (r : SI.region) -> ends_with r.SI.r_key ("a:" ^ actor))
              (Lazy.force regions) with
      | [ r ] -> Some r
      | _ -> None in
  Hashtbl.iter (fun n h ->
      if n <> "" && n.[0] <> '$' && March_tir.Hot_reload.is_slot_fn cfg n then begin
        let region =
          match March_tir.Provenance.span_of n with
          | Some sp when sp.March_ast.Ast.start_line > 0 ->
            SI.region_of (Lazy.force regions) sp
          | _ -> actor_region n in
        Option.iter (fun r -> March_cas.Cas.store_source store h (SI.region_text r)) region
      end)
    hr_impl_hashes
(* The z3 a build's refinement verdicts depend on: its version, the limits
   and the platform, or its absence ([Solver.cas_tag]; never runs z3). *)
let z3_cas_tag () = March_refine.Solver.cas_tag ()

(* One warning per run when z3 is missing, broken or not the pinned version
   (specs/2026-11-02-bundled-z3-design.md), and only for a run with
   refinement obligations in the user's own files: every run also checks the
   stdlib's, which would otherwise make hello-world warn.  The span is the
   entry file's first line, so it is shown (and replayed on a warm build) like
   any user diagnostic. *)
let report_z3 errors ~filename ~user_files =
  let own (f : string) = f = filename || List.mem f user_files in
  let user_obligation =
    List.exists
      (fun (o : March_refinecheck.Obligation.t) -> own o.span.March_ast.Ast.file)
      (March_refinecheck.Obligation.all ())
  in
  if user_obligation then begin
    let span =
      { March_ast.Ast.file = filename; start_line = 1; start_col = 0; end_line = 1; end_col = 0 }
    in
    let pin = March_refine.Z3_pin.version in
    let fix =
      Printf.sprintf
        "Reinstall the March toolchain (`forge toolchain install`), or set MARCH_Z3 to a z3 %s binary." pin
    in
    let unavailable msg =
      March_errors.Errors.warning errors ~code:March_errors.Code.solver_unavailable ~span
        ("Refinements were not checked: " ^ msg ^ " " ^ fix)
    in
    match March_refine.Refine.run_report () with
    | None | Some (March_refine.Solver.Healthy _) -> ()
    | Some (March_refine.Solver.Missing bundled) ->
      unavailable
        (Printf.sprintf
           "no z3 found (looked in MARCH_Z3, next to march at %s, and on PATH)."
           (Filename.dirname bundled))
    | Some (March_refine.Solver.Broken { path; reason })
      when not (March_refine.Refine.solver_unusable ()) ->
      (* z3 worked, then died or hung: say what was lost, not that nothing
         was checked. *)
      March_errors.Errors.warning errors ~code:March_errors.Code.solver_unavailable ~span
        (Printf.sprintf
           "Some refinements were not checked: z3 at %s %s; %d of %d queries got no answer. %s"
           path reason !March_refine.Refine.queries_unanswered !March_refine.Refine.queries_asked fix)
    | Some (March_refine.Solver.Broken { path; reason }) ->
      unavailable (Printf.sprintf "z3 at %s %s." path reason)
    | Some (March_refine.Solver.Mismatch { path; version; _ }) ->
      March_errors.Errors.warning errors ~code:March_errors.Code.solver_version_mismatch ~span
        (Printf.sprintf
           "Using z3 %s from %s, but this toolchain is pinned to z3 %s; refinement verdicts may differ from CI."
           version path pin)
  end

(* An @invariant or refinement predicate as the HCR schema records it, for
   forge's deploy gate (schema_migration.ml re-parses it).  The grammar is
   docs/hot-code-reload.md's "What expressions are allowed in @invariant";
   anything outside it raises [Invalid_argument]. *)
let rec hcr_pred_to_string (e : March_ast.Ast.expr) : string =
  let open March_ast.Ast in
  match e with
  | ELit (LitInt n, _)    -> string_of_int n
  | ELit (LitBool b, _)   -> if b then "true" else "false"
  | EVar { txt; _ }       -> txt
  | EField (base, field, _) ->
    hcr_pred_to_string base ^ "." ^ field.txt
  (* Binary operators: &&, ||, arithmetic, comparisons *)
  | EApp (EVar { txt = ("&&"|"||"|"+"|"-"|"*"|"/"|"%"
                       |"=="|"!="|"<"|">"|"<="|">=" as op); _ },
          [l; r], _) ->
    "(" ^ hcr_pred_to_string l ^ " " ^ op ^ " " ^ hcr_pred_to_string r ^ ")"
  (* Unary operators *)
  | EApp (EVar { txt = "not"; _ }, [inner], _) ->
    "!(" ^ hcr_pred_to_string inner ^ ")"
  | EApp (EVar { txt = "negate"; _ }, [inner], _) ->
    "-" ^ hcr_pred_to_string inner
  (* Single-argument measure/function calls *)
  | EApp (EVar { txt = fn_name; _ }, [arg], _) ->
    fn_name ^ "(" ^ hcr_pred_to_string arg ^ ")"
  | _ -> raise (Invalid_argument "pred_to_string")

(* The first sub-expression of [e] outside [hcr_pred_to_string]'s grammar. *)
let rec hcr_pred_unsupported (e : March_ast.Ast.expr) : March_ast.Ast.expr option =
  let open March_ast.Ast in
  match e with
  | ELit ((LitInt _ | LitBool _), _) | EVar _ -> None
  | EField (base, _, _) -> hcr_pred_unsupported base
  | EApp (EVar { txt = ("&&"|"||"|"+"|"-"|"*"|"/"|"%"
                       |"=="|"!="|"<"|">"|"<="|">="); _ }, [l; r], _) ->
    (match hcr_pred_unsupported l with None -> hcr_pred_unsupported r | some -> some)
  | EApp (EVar _, [inner], _) -> hcr_pred_unsupported inner
  | _ -> Some e

(* G3 (specs/2026-11-04-lemmas-hcr-actors-choreography-design.md): an
   @invariant the deploy gate cannot read would make every hot deploy of
   its actor refused, so a --hot-reload build says so at the invariant: an
   error, or a warning when --accept-unproved names the actor (or
   <Actor>.state), which signs that override into the image. *)
let hcr_invariant_diags (decls : March_ast.Ast.decl list) : March_errors.Errors.diagnostic list =
  let errors = March_errors.Errors.create () in
  let rec walk (decls : March_ast.Ast.decl list) =
    List.iter (fun (d : March_ast.Ast.decl) ->
        match d with
        | March_ast.Ast.DActor (_, name, adef, _) ->
          (match adef.March_ast.Ast.actor_invariant with
           | None -> ()
           | Some inv ->
             match hcr_pred_unsupported inv with
             | None -> ()
             | Some bad ->
               let actor = name.March_ast.Ast.txt in
               let law = actor ^ ".state" in
               let accepted = List.mem actor !accept_unproved || List.mem law !accept_unproved in
               let span = March_typecheck.Typecheck_types.span_of_expr bad in
               let msg = Printf.sprintf
                   "the `@invariant` of `%s` can't be checked across a hot deploy" actor in
               let notes = [
                 "forge deploy hot proves that the running version's invariant implies the \
                  new one, and it reads only comparisons, arithmetic, `&&`, `||`, `not`, \
                  field access and one-argument measures such as `len`";
                 (if accepted then
                    Printf.sprintf "--accept-unproved names `%s`: this build's deploys go \
                                    out with that law unproved, and the reload server's \
                                    audit log records it" law
                  else
                    Printf.sprintf "every deploy of `%s` would be refused; to build it \
                                    anyway, pass `--accept-unproved %s`, which signs the \
                                    override into the patch and is audited" actor law) ] in
               let add = if accepted then March_errors.Errors.warning else March_errors.Errors.error in
               add errors ~code:March_errors.Code.invariant_not_deploy_checkable ~span msg;
               (match errors.March_errors.Errors.diagnostics with
                | d :: rest -> errors.March_errors.Errors.diagnostics <-
                    { d with March_errors.Errors.notes = d.March_errors.Errors.notes @ notes } :: rest
                | [] -> ()))
        | March_ast.Ast.DMod (_, _, inner, _) -> walk inner
        | _ -> ()) decls in
  walk decls;
  List.rev errors.March_errors.Errors.diagnostics

(* CAS cache-key fragment — hot reload changes codegen, so it MUST key the cache. *)
let hr_cas_tag () = match !hot_reload_prefix with
  | Some p ->
    (* --accept-unproved is written into the image's schemas (the server
       audits it), so a build with a different override is a different
       artifact. *)
    ("hr:" ^ p) :: (if !accept_unproved = [] then []
                    else ["accept-unproved:" ^ String.concat "," (List.sort_uniq compare !accept_unproved)])
  | None -> []
(* The sanitizer MARCH_SANITIZE selects, or [None] when it is unset.
   [Some "thread"] is TSAN; every other value (1, address, "", ...) is
   ASAN+UBSan.  THE one reading of MARCH_SANITIZE: the clang flag
   ([sanitize_clang_flag]) and the CAS tag ([codegen_cas_tags]) both derive
   from it, so the key can never be coarser than the build.  It was: the tag
   was a bare "sanitize" for any value, so a MARCH_SANITIZE=1 compile after a
   MARCH_SANITIZE=thread one of the same program hit the cache and was handed
   the TSAN binary, reported as "(cached)". *)
let sanitize_mode () =
  match Sys.getenv_opt "MARCH_SANITIZE" with
  | None -> None
  | Some "thread" -> Some "thread"
  | Some _ -> Some "address"

(** Inline refcount fast path (lib/tir/llvm_rc_inline.ml): rewrite a finished
    module's refcount calls to inline twins. Off for wasm (its runtime's
    refcount entry points are no-ops), for sanitizer builds (they keep the
    runtime's accesses visible), and with MARCH_NO_INLINE_RC=1. *)
let maybe_inline_rc target ir =
  if March_tir.Llvm_emit.is_wasm_target target
  || sanitize_mode () <> None
  || Lazy.force March_tir.Llvm_rc_inline.env_disabled
  then ir
  else March_tir.Llvm_rc_inline.rewrite ir

(** --rc-trace (or MARCH_RC_TRACE=1): site ids before every refcount /
    alloc / free call plus the site table (lib/tir/llvm_rc_trace.ml). Native
    targets only: the wasm/js runtimes have no trace. THE one reading of the
    switch; the CAS tag ([codegen_cas_tags]) derives from it too. *)
let rc_trace_enabled () =
  !rc_trace || Sys.getenv_opt "MARCH_RC_TRACE" = Some "1"

(** Every post-emission text rewrite, in order: site ids first (they tag the
    runtime calls by name), then the inline refcount twins (which rename
    those calls). *)
(* MARCH_UNITS=1|<n>|module (experimental, default 1): emit the program as
   that many LLVM units and compile them separately
   (lib/tir/llvm_units.ml; specs/plans/2026-12-21-compiler-speed-parallel-plan.md,
   B3).  Unset, empty or 1 is one unit: nothing changes. *)
let units_request : unit -> March_tir.Llvm_units.spec option =
  let v = lazy (
    match Sys.getenv_opt "MARCH_UNITS" with
    | None -> None
    | Some s ->
      (match March_tir.Llvm_units.spec_of_string s with
       | Ok spec -> spec
       | Error msg -> Printf.eprintf "march: %s\n%!" msg; exit 2)) in
  fun () -> Lazy.force v

let finish_ir target ir =
  let ir =
    if rc_trace_enabled ()
    && not (March_tir.Llvm_emit.is_wasm_target target)
    && target <> March_tir.Llvm_emit.Js
    then March_tir.Llvm_rc_trace.rewrite ir else ir in
  maybe_inline_rc target ir

(* [finish_ir] for the units of a split build other than the shared one,
   handed to the emitter so that it runs where the unit is emitted (in a
   child process when units are emitted in parallel).  [None] when the driver
   must see those units' text as emitted first: a shell node's identity table
   is built from it. *)
let units_finish target : (string -> string) option =
  if !shell_ident_decls <> None then None else Some (finish_ir target)

(* -DMARCH_RC_CHECKS turns on the runtime's checked extras (a march_free of a
   shared object aborts; the TRMC hole fill is verified, see
   Llvm_toplevel.rc_checks); it rides on the sanitize flag so the runtime
   objects and the IR that calls into them are built from one predicate. *)
let sanitize_clang_flag () =
  match sanitize_mode () with
  | Some "thread" -> " -fsanitize=thread -g -DMARCH_RC_CHECKS"
  | Some _ -> " -fsanitize=address,undefined -DMARCH_RC_CHECKS"
  | None -> ""

(* ---- Sanitizer toolchain probe (macOS) ---------------------------------
   Apple clang 17 (Xcode 26.x) and Homebrew LLVM 21 ship an ASAN runtime that
   DEADLOCKS before main() on macOS 26: AsanInitInternal ->
   InitializeShadowMemory -> get_dyld_hdr -> dyld_shared_cache_iterate_text_swift
   -> _Block_copy -> malloc -> the ASAN malloc zone -> AsanInitFromRtl, which
   spins forever on the init lock its own caller holds.  A plain C hello world
   built with `clang -fsanitize=address` hangs the same way, so it is not
   March's runtime; the same toolchain's TSAN runtime segfaults at startup.
   Homebrew LLVM 22's compiler-rt starts fine.  Measured 2026-10-07, M3 Max,
   macOS 26.6.1 (see specs/progress/2026-10-07-macos-asan-hang.md).

   So on a macOS host a sanitizer build first proves its C compiler's
   sanitizer runtime can start: it compiles and runs a trivial C program with
   the same -fsanitize flags, bounded by a deadline.  If the default `clang`
   fails, a Homebrew LLVM clang that passes is used instead (with a note);
   if none passes, the driver stops with an explanation instead of emitting a
   binary that hangs silently.  MARCH_SANITIZE_CC names the compiler to use
   (still probed).  Verdicts are cached on disk, keyed on the compiler's
   `--version`, the flags and the kernel release, so the probe costs one
   C compile per toolchain/OS combination.  Linux hosts are not probed (their
   sanitizer runtimes work; CI's sanitize-gate covers them). *)

let host_is_darwin =
  let v = lazy (
    try
      let ic = Unix.open_process_in "uname -s 2>/dev/null" in
      let l = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      String.trim l = "Darwin"
    with _ -> false) in
  fun () -> Lazy.force v

let host_kernel_release =
  let v = lazy (
    try
      let ic = Unix.open_process_in "uname -r 2>/dev/null" in
      let l = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      String.trim l
    with _ -> "") in
  fun () -> Lazy.force v

(* Run [prog] with stdout/stderr discarded; [true] iff it exits 0 within
   [deadline] seconds.  A hung probe gets SIGTERM, then SIGKILL. *)
let run_bounded ~(deadline : float) (prog : string) : bool =
  let devnull = Unix.openfile "/dev/null" [Unix.O_RDWR] 0 in
  let pid =
    try Some (Unix.create_process prog [| prog |] devnull devnull devnull)
    with Unix.Unix_error _ -> None in
  Unix.close devnull;
  match pid with
  | None -> false
  | Some pid ->
    let t0 = Unix.gettimeofday () in
    let rec wait () =
      match Unix.waitpid [Unix.WNOHANG] pid with
      | 0, _ ->
        if Unix.gettimeofday () -. t0 > deadline then begin
          (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
          Unix.sleepf 0.5;
          (match Unix.waitpid [Unix.WNOHANG] pid with
           | 0, _ ->
             (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
             ignore (Unix.waitpid [] pid)
           | _ -> ());
          false
        end else (Unix.sleepf 0.02; wait ())
      | _, Unix.WEXITED 0 -> true
      | _, _ -> false
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
    in
    wait ()

let sanitizer_probe_cache_dir () =
  match Sys.getenv_opt "HOME" with
  | Some h when h <> "" ->
    Some (Filename.concat (Filename.concat (Filename.concat h ".march") "cache")
            "sanitizer-probe")
  | _ -> None

(* Does [cc]'s sanitizer runtime (for [flag]) start on this host? *)
let sanitizer_runtime_works (cc : string) (flag : string) : bool =
  match March_cas.Runtime_archive.cc_identity cc with
  | None -> false   (* `cc --version` failed: not a usable compiler *)
  | Some ident ->
    let key = March_cas.Blake3.hash_string
        (String.concat "\x00" ["v1"; ident; flag; host_kernel_release ()]) in
    let cache_file =
      Option.map (fun d -> Filename.concat d key) (sanitizer_probe_cache_dir ()) in
    let cached =
      match cache_file with
      | Some f when Sys.file_exists f ->
        (try
           let ic = open_in f in
           let l = try input_line ic with End_of_file -> "" in
           close_in ic; Some (String.trim l = "ok")
         with Sys_error _ -> None)
      | _ -> None in
    match cached with
    | Some v -> v
    | None ->
      let dir = Filename.temp_dir "march_sanprobe" "" in
      let src = Filename.concat dir "probe.c" in
      let exe = Filename.concat dir "probe" in
      let ok =
        try
          let oc = open_out src in
          output_string oc
            "#include <stdio.h>\n#include <stdlib.h>\n\
             int main(void){char *p=malloc(16);p[0]='o';\
             printf(\"%c\\n\",p[0]);free(p);return 0;}\n";
          close_out oc;
          let rc = Sys.command (Printf.sprintf "%s%s -o %s %s > /dev/null 2>&1"
                                  cc flag (Filename.quote exe) (Filename.quote src)) in
          rc = 0 && run_bounded ~deadline:10.0 exe
        with Sys_error _ -> false in
      List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [src; exe];
      (try Sys.rmdir dir with Sys_error _ -> ());
      (match cache_file, sanitizer_probe_cache_dir () with
       | Some f, Some d ->
         (try
            ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote d)));
            let tmp = f ^ Printf.sprintf ".%d.tmp" (Unix.getpid ()) in
            let oc = open_out tmp in
            output_string oc (if ok then "ok\n" else "fail\n");
            close_out oc;
            Sys.rename tmp f
          with Sys_error _ -> ())
       | _ -> ());
      ok

(* The C compiler for a NATIVE build: plain "clang", except for a sanitizer
   build on a macOS host, where it is the first candidate whose sanitizer
   runtime passes [sanitizer_runtime_works].  Memoized: both the CAS key
   ([build_cas_key]) and the clang invocation read it. *)
let native_cc =
  let v = lazy (
    match sanitize_mode () with
    | None -> "clang"
    | Some _ when not (host_is_darwin ()) -> "clang"
    | Some mode ->
      let flag = sanitize_clang_flag () in
      let explicit = match Sys.getenv_opt "MARCH_SANITIZE_CC" with
        | Some s when String.trim s <> "" -> Some (String.trim s)
        | _ -> None in
      let candidates = match explicit with
        | Some cc -> [cc]
        | None ->
          "clang"
          :: List.filter Sys.file_exists
               ["/opt/homebrew/opt/llvm/bin/clang"; "/usr/local/opt/llvm/bin/clang"] in
      match List.find_opt (fun cc -> sanitizer_runtime_works cc flag) candidates with
      | Some cc ->
        if explicit = None && cc <> "clang" then
          Printf.eprintf
            "march: MARCH_SANITIZE: the default clang's %s runtime does not start \
             on this macOS; using %s instead (set MARCH_SANITIZE_CC to choose)\n%!"
            mode cc;
        cc
      | None ->
        let tried = String.concat ", " candidates in
        Printf.eprintf
          "march: MARCH_SANITIZE=%s: no C compiler on this host builds a \
           program with the %s sanitizer that starts (tried: %s).\n\
          \  A trivial C program built with `<cc>%s` hangs or crashes before \
           main().\n\
          \  Known cause: Apple clang 17 / LLVM 21 compiler-rt on macOS 26 \
           deadlock in ASAN init (and their TSAN segfaults).\n\
          \  Fix: `brew install llvm` (LLVM 22+ works) or point \
           MARCH_SANITIZE_CC at a clang whose sanitizer runtime works.\n%!"
          (Option.value (Sys.getenv_opt "MARCH_SANITIZE") ~default:"")
          mode tried flag;
        exit 1) in
  fun () -> Lazy.force v

(* CAS tag for the sanitizer build's C compiler: switching compilers (e.g.
   from a hanging Apple clang build to Homebrew LLVM) must not serve the old
   binary from the cache.  Only for native sanitizer builds on macOS, where
   [native_cc] can differ from "clang". *)
let sanitize_cc_tag (target : March_tir.Llvm_emit.target_config) : string list =
  let native = match target with March_tir.Llvm_emit.Native -> true | _ -> false in
  if sanitize_mode () = None || not native || not (host_is_darwin ()) then []
  else
    let cc = native_cc () in
    match March_cas.Runtime_archive.cc_identity cc with
    | Some id -> ["sancc:" ^ id]
    | None -> ["sancc:" ^ cc]

(* CAS cache-key fragments for the remaining toggles that alter the emitted
   binary: MARCH_SANITIZE adds -fsanitize to the clang link (the tag carries
   the mode; see [sanitize_mode]), MARCH_HTTP_EVLOOP adds
   -DMARCH_HTTP_USE_EVLOOP, --fast-math changes IR emission, and
   --debug/--debug-tui add -g. Any toggle missing here lets a cached artifact
   silently shadow the requested codegen. (MARCH_DEBUG_RUNTIME is deliberately
   absent: it only affects the interpreter/JIT runtime .so, which is keyed by
   its own flags_sig content key.) *)
(* Version of the C-runtime compilation FLAGS (as opposed to its source, which
   compiler_identity/runtime_identity already digest).  compilation_hash mixes in
   the compiler executable's bytes, but a released/cached toolchain can serve a
   binary built with a DIFFERENT set of runtime cflags (e.g. before/after adding
   -fno-strict-aliasing -fwrapv) whenever the exe digest happens to match — the
   flags themselves are not otherwise in the key.  Bump this whenever the runtime
   clang/cc invocation flags change so no stale artifact can shadow the new ABI.
   v2 = runtime now built with -fno-strict-aliasing -fwrapv. *)
(* Whether a native build links the vendored mimalloc as march_alloc's
   allocator (runtime/march_alloc.h).  Off under any sanitizer (ASAN/TSAN
   replace malloc and must see every allocation), for --compile-so patches
   (they carry no runtime), and when MARCH_MALLOC=libc asks for plain libc
   malloc (A/B and debugging).  Whether the vendored sources are actually
   present is checked where the link line is built; this is the part the CAS
   key needs. *)
let mimalloc_requested () =
  sanitize_mode () = None
  && not !compile_so
  && Sys.getenv_opt "MARCH_MALLOC" <> Some "libc"

let codegen_cas_tags () =
  "rtcflags2"
  :: (if mimalloc_requested () then ["mimalloc"] else [])
  @ (match sanitize_mode () with Some m -> ["sanitize=" ^ m] | None -> [])
  (* No "trmc" tag: TRMC always runs (--trmc/--no-trmc were removed
     2026-09-22), so there is no non-TRMC artifact for a TRMC build to be
     confused with.  Dropping the tag changed every CAS key once. *)
  @ (if (try Sys.getenv "MARCH_HTTP_EVLOOP" = "1" with Not_found -> false)
     then ["evloop"] else [])
  @ (if !fast_math then ["fast-math"] else [])
  @ (if !wasm_tracing_heap then ["wasm-tracing-heap"] else [])
  (* --pin-main changes the emitted entry point (march_spawn_main_pinned
     instead of march_spawn_main), so a non-pinned cached artifact must never
     satisfy a --pin-main build -- the failure would be a GUI program that
     silently does not own the main thread. *)
  @ (if !March_tir.Llvm_toplevel.pin_main then ["pin-main"] else [])
  @ (if !debug_mode || !debug_tui_mode then ["dbg"] else [])
  (* --debug-info changes the emitted IR (DISubprogram/!dbg per function)
     and the clang link (-g); a non-debug cached artifact must never satisfy
     a --debug-info build. *)
  @ (if !debug_info then ["dbginfo"] else [])
  (* --disable-pass changes the emitted program; the bisector depends on a
     probe never being satisfied by a build with the pass still on. *)
  @ (match March_tir.Pass_switch.cas_tag () with Some t -> [t] | None -> [])
  (* MARCH_UNWIND adds cleanup pads to the emitted code (lib/tir/unwind.ml). *)
  @ (match March_tir.Unwind.cas_tag () with Some t -> [t] | None -> [])
  (* --test changes the emitted program: [lower_module ~test_mode] builds a
     test-runner entry point instead of the ordinary one, and the
     capability-passing elaboration runs only in a test build.  Without this
     the two share a cache entry and whichever built first wins — `forge build`
     could hand you the test runner, or `forge test` the plain binary.  (This
     predates capability passing; it was found by compiling the same file both
     ways and getting the same artifact.) *)
  @ (if !do_test then ["test"] else [])
  @ (if cap_mocking () then ["capdisp"] else [])
  (* MARCH_NO_INLINE_RC=1 turns off the inline refcount fast path, which changes
     the emitted code without changing the compiler binary. *)
  @ (if Lazy.force March_tir.Llvm_rc_inline.env_disabled then ["noinlinerc"] else [])
  (* --rc-trace / MARCH_RC_TRACE=1 adds a site-id store before every refcount
     call and a site table; a release artifact must never satisfy it (the
     report would then show every event at site -1) nor the reverse. *)
  @ (if rc_trace_enabled () then ["rctrace"] else [])
  (* MARCH_UNITS (experimental): the program is emitted as several LLVM
     units, a different binary from the same source.  Tagged by the request,
     so a build that falls back to one unit ([effective_units]) has its own
     entry too and never shares one with a default build. *)
  @ (match units_request () with
     | Some s -> ["units=" ^ March_tir.Llvm_units.string_of_spec s] | None -> [])
  (* MARCH_NO_HOF_SPEC=1 turns off Hof_spec, which changes the emitted code
     without changing the compiler binary: without this tag an A/B run reuses
     whichever variant was cached first. *)
  @ (if Lazy.force March_tir.Contract_pipeline.hof_spec_env_disabled then ["nohofspec"] else [])
  (* MARCH_NO_NATIVEARR_FUSION=1 turns off NativeArray map/map2 chain fusion;
     same reason as nohofspec. *)
  @ (if Lazy.force March_tir.Contract_pipeline.nativearr_fusion_env_disabled then ["nonafuse"] else [])
  (* MARCH_NO_OWNED_CALLS=1 turns off owned-call drop fusion; same reason. *)
  @ (if Lazy.force March_tir.Contract_pipeline.owned_calls_env_disabled then ["noowncall"] else [])
  (* MARCH_NO_OWNED_LOOP_ARGS=1 turns off borrow inference's owned-loop-
     argument rule (lib/tir/borrow.ml); same reason. *)
  @ (if Lazy.force March_tir.Borrow.owned_loop_args_env_disabled then ["noownloop"] else [])
  (* MARCH_NO_UNBOX=1 classifies every type Boxed, which changes the emitted
     code without changing the compiler binary: without this tag an A/B run
     reuses whichever variant was cached first. *)
  @ (if Lazy.force March_tir.Contract_pipeline.unboxing_env_disabled then ["nounbox"] else [])

(** Parse --target string into Llvm_emit.target_config. *)
let parse_target s =
  match String.lowercase_ascii s with
  | "native" -> March_tir.Llvm_emit.Native
  | "wasm64-wasi" | "wasm64" -> March_tir.Llvm_emit.Wasm64Wasi
  | "wasm32-wasi" | "wasm32" -> March_tir.Llvm_emit.Wasm32Wasi
  | "wasm32-unknown-unknown" | "wasm-browser" | "browser" -> March_tir.Llvm_emit.Wasm32Unknown
  | "js" | "javascript" -> March_tir.Llvm_emit.Js
  (* glibc floor 2.36 matches the deploy image (debian:bookworm-slim ships glibc
     2.36) and, crucially, is the minimum that TLS builds need: the target
     libcrypto.so.3 references GLIBC_2.34 symbols (pthread_getspecific@2.34,
     dlsym/dlclose@2.34 — that's where libdl merged into libc) plus stat@2.33,
     which a lower floor's libc doesn't provide, so `ld.lld
     --no-allow-shlib-undefined` rejects the link.  Bumping from 2.31→2.36 trades
     pre-bookworm portability (which the hot-deploy target does not need) for a
     TLS-capable cross link.  See specs/…cross-compile-linux-hot-deploy-design.md
     §5 (P3). *)
  | "linux/amd64" | "linux/x86_64" | "linux-x86_64" ->
    March_tir.Llvm_emit.(LinuxGnu { arch = X86_64; glibc_min = "2.36" })
  | "linux/arm64" | "linux/aarch64" | "linux-arm64" ->
    March_tir.Llvm_emit.(LinuxGnu { arch = Arm64; glibc_min = "2.36" })
  | other ->
    Printf.eprintf "march: unknown target '%s'\n  Valid targets: native, linux/amd64, linux/arm64, wasm64-wasi, wasm32-wasi, wasm32-unknown-unknown, js\n" other;
    exit 1

(* ------------------------------------------------------------------ *)
(* CAS cache key                                                       *)
(* ------------------------------------------------------------------ *)

(** Whether an executable `ld.lld` is on PATH (what `clang -fuse-ld=lld`
    runs).  Looked up once per process. *)
let ld_lld_on_path : bool Lazy.t = lazy (
  match Sys.getenv_opt "PATH" with
  | None -> false
  | Some path ->
    List.exists (fun dir ->
        dir <> ""
        && (let p = Filename.concat dir "ld.lld" in
            try Unix.access p [ Unix.X_OK ]; true with Unix.Unix_error _ -> false))
      (String.split_on_char ':' path))

(** True on an arm64/aarch64 host (the [Native] target's architecture). *)
let host_is_arm64 =
  let v = lazy (
    try
      let ic = Unix.open_process_in "uname -m 2>/dev/null" in
      let l = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      let l = String.lowercase_ascii (String.trim l) in
      l = "arm64" || l = "aarch64"
    with _ -> false) in
  fun () -> Lazy.force v

(** The clang -O level the program's IR is compiled at: [!opt_level] when
    explicitly set in range; otherwise 2 under [--release] and 0 without it.
    A plain [--compile] is a dev build: on a 200-line program clang -O0 takes
    0.56 s where -O2 takes 2.3 s, and forge's own dev builds were already -O0.
    Shared by [build_cas_key] and the clang invocation so the cached-under
    level and the compiled-at level cannot drift apart. *)
let explicit_opt () = !opt_level >= 0 && !opt_level <= 3

let effective_opt () =
  if explicit_opt () then !opt_level else if !release then 2 else 0

(** The -O level of the cached runtime objects (GC, scheduler, allocator,
    HTTP, ...).  They are compiled once and reused across builds, so a dev
    build gains nothing from an -O0 runtime and its programs would run with an
    unoptimised allocator.  An explicit [--opt N] still applies to the runtime
    too, as it always has (an -O0 runtime is what you want under a debugger). *)
(* The unit split a build actually uses.  One unit, whatever MARCH_UNITS
   says, for: an optimised build (the plan's Global constraints: release
   keeps single-unit emission), --debug-info (its metadata ids are one
   program-wide sequence), --rc-trace (site ids restart per unit), a
   --compile-so patch (its slot cells and epoch are private to one module)
   and every non-native target. *)
let effective_units target : March_tir.Llvm_units.spec option =
  match units_request () with
  | None -> None
  | Some _ when effective_opt () >= 2 || !debug_info || rc_trace_enabled ()
                || !compile_so
                || March_tir.Llvm_emit.is_wasm_target target
                || target = March_tir.Llvm_emit.Js -> None
  | Some s -> Some s

(* How many unit compiles run at once (B3p, experimental): MARCH_UNITS_JOBS,
   else one per CPU, never more than there are units.  1 is serial. *)
let units_jobs (n_units : int) : int =
  let wanted =
    match Option.bind (Sys.getenv_opt "MARCH_UNITS_JOBS") int_of_string_opt with
    | Some j when j >= 1 -> j
    | Some _ | None -> Domain.recommended_domain_count () in
  max 1 (min wanted n_units)

(* How many processes emit a split build's units (experimental):
   MARCH_UNITS_EMIT_JOBS, else [MARCH_UNITS_JOBS], else one per CPU.  1 is
   serial emission in this process.  [Llvm_units.emit] never starts more
   children than there are units to give them. *)
let units_emit_jobs () : int =
  match Option.bind (Sys.getenv_opt "MARCH_UNITS_EMIT_JOBS") int_of_string_opt with
  | Some j when j >= 1 -> j
  | Some _ | None -> units_jobs max_int

(* [March_tir.Llvm_units.fork_map]: each thunk in a forked child, its result
   read back over a pipe; [meanwhile] here while they run.

   A child is this process at the moment of the fork, so it needs no
   arguments and shares nothing afterwards.  It leaves with [Unix._exit]: the
   parent's [at_exit] actions (publishing the IR file, removing temporaries)
   and its buffered output are not the child's to run or flush.  Any failure
   (fork refused, a child that raised, exited non-zero or was killed, a short
   read) gives [None], and the caller does the work in this process, where an
   exception is raised as it always was.  An exception in [meanwhile] is
   re-raised once the children are gone.

   MARCH_UNITS_EMIT_DEBUG, for the tests: any value prints one line saying
   how many children ran and whether their results were used; [fail] also
   makes every child exit before it emits, to exercise the fall-back. *)
let units_fork_map ~(meanwhile : unit -> unit) (thunks : (unit -> string) list)
  : string list option =
  let debug = Sys.getenv_opt "MARCH_UNITS_EMIT_DEBUG" in
  let report ok =
    if debug <> None then
      Printf.eprintf "[units] emit: %d children, %s\n%!" (List.length thunks)
        (if ok then "ok" else "failed; emitting in this process") in
  flush stdout; flush stderr;
  let started : (int * Unix.file_descr) list ref = ref [] in     (* newest first *)
  let abandon () =
    List.iter (fun (pid, fd) ->
        (try Unix.close fd with Unix.Unix_error _ -> ());
        (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
        (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ()))
      !started;
    started := [] in
  let spawn (thunk : unit -> string) =
    let r, w = Unix.pipe () in
    match Unix.fork () with
    | 0 ->
      (try
         Unix.close r;
         (* The child's own allocation is small beside the heap it shares
            with the parent copy-on-write; a major collection would mark, and
            so copy, all of it.  Let the heap grow instead. *)
         Gc.set { (Gc.get ()) with Gc.space_overhead = 1000 };
         if debug = Some "fail" then Unix._exit 3;
         let s = thunk () in
         let oc = Unix.out_channel_of_descr w in
         output_string oc s;
         flush oc;
         Unix._exit 0
       with _ -> Unix._exit 3)
    | pid -> Unix.close w; started := (pid, r) :: !started
    | exception e -> Unix.close r; Unix.close w; raise e in
  match List.iter spawn thunks with
  | exception (Unix.Unix_error _ | Failure _ | Invalid_argument _) -> abandon (); report false; None
  | () ->
    (match meanwhile () with
     | exception e -> abandon (); raise e
     | () ->
       let chunk = Bytes.create 65536 in
       let read_all fd =
         let b = Buffer.create (1 lsl 20) in
         let rec go () =
           match Unix.read fd chunk 0 (Bytes.length chunk) with
           | 0 -> ()
           | n -> Buffer.add_subbytes b chunk 0 n; go ()
           | exception Unix.Unix_error (Unix.EINTR, _, _) -> go () in
         go ();
         Buffer.contents b in
       (* In start order.  A later child that finishes first waits with its
          pipe full; it has done its work by then. *)
       let results =
         List.map (fun (pid, fd) ->
             let s = try Some (read_all fd) with Unix.Unix_error _ -> None in
             (try Unix.close fd with Unix.Unix_error _ -> ());
             let rec wait () =
               match Unix.waitpid [] pid with
               | _, Unix.WEXITED 0 -> true
               | _ -> false
               | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
               | exception Unix.Unix_error _ -> false in
             if wait () then s else None)
           (List.rev !started) in
       started := [];
       let ok = List.for_all (function Some s -> s <> "" | None -> false) results in
       report ok;
       if ok then Some (List.filter_map Fun.id results) else None)

(* Run each (unit, shell command, log file) with its output in the log, at
   most [jobs] at a time, in the order given.  The result pairs each unit
   with its exit status ([None]: never started, because an earlier unit had
   already failed).  A command killed by a signal counts as 128 + the signal
   number, as a shell reports it. *)
let run_unit_compiles ~(jobs : int) (cmds : (int * string * string) list)
  : (int * int option) list =
  let results : (int, int) Hashtbl.t = Hashtbl.create 16 in
  let running : (int * int) list ref = ref [] in      (* pid, unit *)
  let failed = ref false in
  let reap ~block =
    let still = ref [] in
    List.iter (fun (pid, k) ->
        match Unix.waitpid [ Unix.WNOHANG ] pid with
        | 0, _ -> still := (pid, k) :: !still
        | _, st ->
          let rc = match st with
            | Unix.WEXITED c -> c
            | Unix.WSIGNALED sg | Unix.WSTOPPED sg -> 128 + abs sg in
          if rc <> 0 then failed := true;
          Hashtbl.replace results k rc
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> still := (pid, k) :: !still)
      !running;
    let progressed = List.length !still < List.length !running in
    running := List.rev !still;
    if block && not progressed && !running <> [] then Unix.sleepf 0.002
  in
  let start (k, cmd, log) =
    let fd = Unix.openfile log [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
    let devnull = Unix.openfile "/dev/null" [ Unix.O_RDONLY ] 0 in
    let pid =
      Fun.protect ~finally:(fun () -> Unix.close fd; Unix.close devnull) (fun () ->
          Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; cmd |] devnull fd fd) in
    running := !running @ [ (pid, k) ]
  in
  List.iter (fun cmd ->
      while List.length !running >= jobs do reap ~block:true done;
      reap ~block:false;
      if not !failed then start cmd)
    cmds;
  while !running <> [] do reap ~block:true done;
  List.map (fun (k, _, _) -> (k, Hashtbl.find_opt results k)) cmds

let runtime_opt () =
  if explicit_opt () then !opt_level else max 2 (effective_opt ())

(** The CAS key's opt component.  "O<n>" when program and runtime share a
    level, which is every explicit [--opt] build and every [--release] build,
    so those keys are unchanged; a default dev build is "O0-rtO2", distinct
    from an explicit [--opt 0] (whose runtime is -O0 too). *)
let opt_cas_tag () =
  let p = effective_opt () and r = runtime_opt () in
  if p = r then Printf.sprintf "O%d" p else Printf.sprintf "O%d-rtO%d" p r

(** Should a build number its fresh names per function
    ([March_tir.Tir_names.fn_local_counters])?  The switch covers the TIR
    passes' names (package B2a) and the emitter's registers and labels
    (package B2b, [Llvm_ctx.fn_scope]).  Yes for a native build below [-O2]:
    the builds whose objects are worth caching per unit, where an edit to one
    function must not rename another's temporaries.  That includes a
    [--hot-reload] server build, which splits into units like any other dev
    build (plan decision 4); its slot hashes are alpha-normalised
    ([March_cas.Serialize]), so they do not see the numbering.  No for a
    release build ([-O2] and up), whose IR must stay the bytes it was before
    the switch existed; and no for the builds that never take the per-unit
    path: a [--compile-so] patch, which `forge` builds at the default level
    against a server built at any level and which therefore keeps one
    numbering, and the JS target.  [MARCH_FN_LOCAL_COUNTERS=0|1] forces it
    either way, for A/B comparison of the two numberings; the setting is part
    of the CAS key ([fnlocal]). *)
let fn_local_counters_requested () =
  match Sys.getenv_opt "MARCH_FN_LOCAL_COUNTERS" with
  | Some "1" -> true
  | Some "0" -> false
  | _ ->
    effective_opt () < 2
    && not !compile_so
    && parse_target !target_str <> March_tir.Llvm_emit.Js

(** Stable string name for a target, used as the CAS key's [~target] component.

    Distinct from [!target_str]: the glibc floor is folded in here, so bumping
    it invalidates cached cross binaries. *)
let cas_target_label (target : March_tir.Llvm_emit.target_config) : string =
  match target with
  | March_tir.Llvm_emit.Native -> "native"
  | March_tir.Llvm_emit.LinuxGnu { arch = March_tir.Llvm_emit.X86_64; glibc_min } ->
    "linux-x86_64-gnu-" ^ glibc_min
  | March_tir.Llvm_emit.LinuxGnu { arch = March_tir.Llvm_emit.Arm64; glibc_min } ->
    "linux-arm64-gnu-" ^ glibc_min
  | March_tir.Llvm_emit.Wasm64Wasi -> "wasm64-wasi"
  | March_tir.Llvm_emit.Wasm32Wasi -> "wasm32-wasi"
  | March_tir.Llvm_emit.Wasm32Unknown -> "wasm32-unknown-unknown"
  | March_tir.Llvm_emit.Js -> "js"

(** Build the CAS cache key: the flag list plus the compilation hash.

    THE only place codegen flags enter the cache key.  A flag that affects the
    emitted binary but is missing from this list makes two semantically
    different builds collide on one cache entry, and the cache then serves the
    wrong binary — a silently stale result, not an error.  Adding a codegen
    flag anywhere in this file means adding it *here*, once.

    Two call sites use this, at two different cache layers: the early
    source-level check in [compile] (keyed on the source digest, before parsing)
    and the post-TIR check (keyed on the module's per-SCC impl hashes).  They
    differ only in [src_hash]; every flag is shared.  The cross-sysroot digest
    is computed here rather than passed in, because it is a pure function of
    [target] and so cannot legitimately diverge between the layers either.

    [MARCH_DEBUG_CASFLAGS=1] prints the resulting key, from both sites. *)
(* The host-library probes of a native link: the OpenSSL flags (Homebrew
   prefixes, else pkg-config) and the compression flags (zlib always; zstd
   and brotli when the build host has their headers, which also switches
   their implementations on in march_compress.c).  Shared by the link
   command and the CAS key: the probe result changes both the binary's
   dependency set and, for zstd/brotli, what it does, so a binary linked
   under one result must never be served for another (it was, measured:
   specs/2026-09-23-static-compile-output-design.md §2.4).  Lazy: a probe
   runs once per invocation, and pkg-config only when no Homebrew prefix
   matched. *)
(* MARCH_TEST_LIBPROBE_ROOT (test hook, test_compiler.ml's libprobe_cas_key
   case): prefix every probed header path with it, and skip pkg-config, so a
   test can make the probe find nothing without touching the host. *)
let probe_test_root = Sys.getenv_opt "MARCH_TEST_LIBPROBE_ROOT"
let probe_exists p =
  Sys.file_exists (match probe_test_root with Some r -> r ^ p | None -> p)

let openssl_probe_flags : string Lazy.t = lazy (
  match find_runtime_file "march_tls.c" with
  | None -> ""
  | Some _ ->
    let dirs = [
      "/opt/homebrew/opt/openssl@3";
      "/opt/homebrew/opt/openssl";
      "/usr/local/opt/openssl@3";
      "/usr/local/opt/openssl";
    ] in
    let found = List.find_opt (fun d ->
        probe_exists (Filename.concat d "include/openssl/ssl.h")) dirs in
    match found with
    | Some d -> Printf.sprintf " -I%s/include -L%s/lib -lssl -lcrypto" d d
    | None ->
      if probe_test_root = None
         && Sys.command "pkg-config --exists openssl 2>/dev/null" = 0
      then " -lssl -lcrypto" else "")

(* zstd and brotli, each [Some link-flags] when the build host has the
   library's header, else [None].  Since the per-codec split (static-output
   design, Stage 3) this decides only whether march_compress_zstd.c /
   march_compress_brotli.c are compiled at all; a program that reaches a
   codec whose library is [None] is refused ([check_codecs_available]), so
   what a binary DOES no longer depends on the host. *)
let zstd_probe : string option Lazy.t = lazy (
  if probe_exists "/opt/homebrew/include/zstd.h" then
    Some " -I/opt/homebrew/include -L/opt/homebrew/lib -lzstd"
  else if probe_exists "/usr/include/zstd.h" then Some " -lzstd"
  else None)

let brotli_probe : string option Lazy.t = lazy (
  if probe_exists "/opt/homebrew/include/brotli/encode.h" then
    Some " -I/opt/homebrew/include -L/opt/homebrew/lib -lbrotlienc -lbrotlidec"
  else if probe_exists "/usr/include/brotli/encode.h" then Some " -lbrotlienc -lbrotlidec"
  else None)

let compress_probe_flags : string Lazy.t = lazy (
  match find_runtime_file "march_compress.c" with
  | None -> ""
  | Some _ ->
    " -lz" ^ Option.value ~default:"" (Lazy.force zstd_probe)
    ^ Option.value ~default:"" (Lazy.force brotli_probe))

(* A program that reaches Compress.Zstd / Compress.Brotli on a host (or a
   target) without that library is a compile error naming the package, not a
   binary that answers Err("... not available") at run time (static-output
   design, decision D3).  Read from the C symbols the emitted code calls
   (Llvm_builtins.called_c_symbols), so a program that never calls a codec
   is never refused for lacking it.  [cross]: cross targets link zlib from
   the sysroot and neither of the others. *)
let check_codecs_available ~(cross : bool) : unit =
  let called = March_tir.Llvm_builtins.called_c_symbols () in
  let uses prefix = List.exists (fun s ->
      String.length s >= String.length prefix
      && String.sub s 0 (String.length prefix) = prefix) called in
  let missing =
    (if uses "march_zstd_" && (cross || Lazy.force zstd_probe = None) then
       [ ("Compress.Zstd", "libzstd",
          "apk add zstd-dev | apt install libzstd-dev | brew install zstd") ] else [])
    @ (if uses "march_brotli_" && (cross || Lazy.force brotli_probe = None) then
         [ ("Compress.Brotli", "libbrotlienc/libbrotlidec",
            "apk add brotli-dev | apt install libbrotli-dev | brew install brotli") ] else [])
  in
  if missing <> [] then begin
    List.iter (fun (m, lib, pkgs) ->
        if cross then
          Printf.eprintf "march: %s is used, but %s is not available for cross targets\n" m lib
        else
          Printf.eprintf "march: %s is used, but %s was not found on this host (%s)\n" m lib pkgs)
      missing;
    exit 1
  end

(* The CAS tag for the probes above (a digest: the flag strings carry host
   paths).  Cross builds link against the sysroot instead, which
   [cross_sysroot_tag] already covers, so the host's probe is not theirs. *)
let probe_cas_tag ~(cross : bool) : string list =
  if cross then []
  else
    let s = Lazy.force openssl_probe_flags ^ "|" ^ Lazy.force compress_probe_flags in
    ["libprobe:" ^ String.sub (Digest.to_hex (Digest.string s)) 0 16]

(* Dependency grants (ocap phase 6, decision 12): the active grants decide
   the verdict (a narrowed grant turns a clean check into a refusal) and the
   emitted program (grant frames), so their digest is a flag tag of every
   compiler cache key: --check's and --compile's source keys (and the
   depend-mode keys built from the same flags) and the interpreter's cached
   capability verdict.  With no grants there is no tag at all, so a
   grant-free build's keys are unchanged. *)
let grants_cas_tag () : string list =
  match March_caps.Dep_grants.digest () with
  | Some h -> [ "grants:" ^ h ]
  | None -> []

let build_cas_key ~(target : March_tir.Llvm_emit.target_config)
      ~(target_label : string) ~(src_hash : string) : string list * string =
  (* Cross-toolchain identity: the target OpenSSL/zlib .so live OUTSIDE the
     repo (~/.cache/march/cross-sysroot), so runtime_identity (which digests
     only runtime/**/*.c and runtime/**/*.h) does NOT cover them.  Fold a digest of the three
     sysroot .so files into cas_flags so re-fetching a different
     OpenSSL/zlib version invalidates cached cross binaries.  The glibc
     floor is already in target_label. *)
  let cross_sysroot_tag =
    match linux_arch_str target with
    | None -> []
    | Some arch ->
      (match cross_sysroot_dir arch with
       | Some d -> ["xsysroot:" ^ cross_sysroot_digest d]
       | None -> [])
  in
  let cas_flags =
    (if !opt_enabled then opt_cas_tag () else "no-opt-" ^ opt_cas_tag ())
    :: Printf.sprintf "pmt%d" !pmap_threshold
    :: (hr_cas_tag () @ ffi_cas_tag () @ codegen_cas_tags ()
        @ sanitize_cc_tag target
        @ (if !compile_so then ["compile-so"] else [])
        (* capstrip: the dead-strip link mode (strip_flag/section_cflags
           below) changes the emitted binary's contents; a pre-strip
           cached artifact must never satisfy a post-strip build or the
           cap inspect silently reports every capability. Mirrors the
           eligibility condition on strip_flag. *)
        @ (if !compile_so || !hot_reload_prefix <> None
           then [] else ["capstrip"])
        (* --cap-sandbox changes the emitted binary (a -D define), so a
           non-sandboxed cached artifact must never satisfy it. *)
        @ (if !cap_sandbox then ["capsandbox"] else [])
        (* Per-function fresh-name numbering changes the emitted names.  It
           follows the -O level unless MARCH_FN_LOCAL_COUNTERS forces it, so
           the level alone does not identify it. *)
        @ (if !March_tir.Tir_names.fn_local_counters then ["fnlocal"] else [])
        (* --static links different archives and checks the result. *)
        @ (if !static_build then ["static"] else [])
        @ (if !cap_strict then ["capstrict"] else [])
        @ grants_cas_tag ()
        (* --target-cpu changes the instructions clang emits (SIMD width),
           so a baseline-ISA cached binary must never satisfy it. *)
        @ (if !target_cpu <> "" then ["cpu:" ^ !target_cpu] else [])
        (* --stdlib-source changes the verdict: a file the stdlib-only
           builtin gate rejects passes under it, so a clean cached check
           must never satisfy the plain spelling (measured: it did, and the
           gate's own driver test went silent on a warm CAS). *)
        @ (if !stdlib_source then ["stdlib-source"] else [])
        @ z3_cas_tag ()
        (* --verify-tir / MARCH_VERIFY_TIR changes no output.  A verified
           compile skips the source-level lookup ([source_cache_bypass]) so
           the verifier always runs; it does reach the post-TIR lookup, but
           only after the whole TIR pipeline, and so the verifier, has run.
           The tag stays so a verified build never stores over or serves
           the plain build's entry. *)
        @ (if March_tir.Tir_verify.enabled () then ["verify-tir"] else [])
        @ cross_sysroot_tag
        @ probe_cas_tag ~cross:(cross_sysroot_tag <> [] || linux_arch_str target <> None)
        @ (if !signing_pubkey <> "" then ["spk:" ^ !signing_pubkey] else [])
        (* --protocol-baseline: the previous protocol versions decide the
           generated `<P>_Msg.compat()` table, so they are part of the binary. *)
        @ (match !protocol_baseline_tag with Some t -> ["pbase:" ^ t] | None -> [])
        @ Schema_migration.baseline_cas_tag ()
        @ (match !shell_ident_tag with Some t -> ["sident:" ^ t] | None -> [])
        @ List.map (fun (p, l) -> "pexpand:" ^ p ^ ":" ^ l)
            (List.sort compare !March_desugar.Desugar_endpoints.expand_labels)) in
  let ch = March_cas.Cas.compilation_hash src_hash ~target:target_label ~flags:cas_flags in
  (if Sys.getenv_opt "MARCH_DEBUG_CASFLAGS" <> None then
     (* [src=] digests only the source/TIR-derived input, so unlike [ch=]
        (which folds in the compiler executable's own digest) it is comparable
        across two compiler builds: a refactor of the CAS hashing must leave it
        unchanged. *)
     Printf.eprintf "MARCH_CASFLAGS: target=%s flags=[%s] src=%s ch=%s\n%!"
       target_label (String.concat "," cas_flags)
       (March_cas.Blake3.hash_string src_hash) ch);
  (cas_flags, ch)

(* ------------------------------------------------------------------ *)
(* Formatter helpers                                                   *)
(* ------------------------------------------------------------------ *)

(** Read a file's contents, returning the string. *)
let read_file path =
  let ic = open_in path in
  let n  = in_channel_length ic in
  let buf = Bytes.create n in
  really_input ic buf 0 n;
  close_in ic;
  Bytes.to_string buf

(** Write [contents] to [path] atomically (via a temp file). *)
let write_file path contents =
  let tmp = path ^ ".fmt.tmp" in
  let oc = open_out tmp in
  output_string oc contents;
  close_out oc;
  Sys.rename tmp path

(* ------------------------------------------------------------------ *)
(* Cross-file import resolver (delegated to march_resolver library)  *)
(* ------------------------------------------------------------------ *)

(** Recursively collect all .march files under [dir].
    (Re-exported from the shared resolver for callers below.) *)
let collect_lib_files = March_resolver.Resolver.collect_lib_files

(* ── TIR-side capability checks outside --compile (ocap phase 3) ──────────
   [cap_findings_of] turns [Cap_static.check_program]'s outcome into the
   findings every mode prints; a program the compiler cannot lower gets one
   [cap_unchecked] warning instead of a verdict. *)
let cap_findings_of (input : March_driver.Cap_static.input)
    (outcome : March_driver.Cap_static.outcome) : March_driver.Cap_static.finding list =
  match outcome with
  | March_driver.Cap_static.Checked fs -> fs
  | March_driver.Cap_static.Unchecked why ->
    let why =
      let n = String.length why in
      if n > 0 && why.[n - 1] = '.' then String.sub why 0 (n - 1) else why in
    let ctx = March_errors.Errors.create () in
    March_errors.Errors.warning ctx ~code:March_errors.Code.cap_unchecked
      ~span:input.March_driver.Cap_static.desugared.March_ast.Ast.mod_name.March_ast.Ast.span
      (Printf.sprintf
         "The capability ceiling and host scopes were not checked: the \
          compiler cannot build this program (%s).\n\
          help: `march --compile` rejects it for that reason; every other \
          capability check ran."
         why);
    List.map (fun d -> March_driver.Cap_static.Diag d) (March_errors.Errors.sorted ctx)

let cap_findings_rejected (fs : March_driver.Cap_static.finding list) =
  List.exists (function
      | March_driver.Cap_static.Bare _ -> true
      | March_driver.Cap_static.Diag d -> d.severity = March_errors.Errors.Error) fs

let print_cap_findings ~src ~filename ~read_file fs =
  List.iter (function
      | March_driver.Cap_static.Bare text -> Printf.eprintf "%s" text
      | March_driver.Cap_static.Diag d ->
        Printf.eprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d))
    fs

(* The interpreter's cached verdict: a program whose TIR-side capability
   checks came back clean is not lowered again until something it is built
   from changes.  Keyed like the --check source key's full walk: the entry's
   bytes and path, the stdlib, every .march file in the entry's directory and
   on MARCH_LIB_PATH (so a dependency's edit is a miss), the flags that change
   the verdict, and (through [compilation_hash]) the compiler and runtime. *)
let interp_cap_cache_key ~src ~filename ~is_js ~test_mode : string option =
  try
    let stdlib_hash = match stdlib_source_hash ~for_js:is_js () with
      | Some (_, h, _) -> h
      | None -> "" in
    let buf = Buffer.create (64 * 1024) in
    Buffer.add_string buf src;
    Buffer.add_string buf stdlib_hash;
    Buffer.add_string buf ("\x00entry:" ^ filename ^ "\x00");
    let lib_path = try Sys.getenv "MARCH_LIB_PATH" with Not_found -> "" in
    let lib_dirs = List.filter (fun d -> d <> "") (String.split_on_char ':' lib_path) in
    let entry_real = (try Unix.realpath filename with Unix.Unix_error _ -> filename) in
    List.iter (fun dir ->
        List.iter (fun fp ->
            let fp_real = (try Unix.realpath fp with Unix.Unix_error _ -> fp) in
            if fp_real <> entry_real then begin
              Buffer.add_string buf ("\x00" ^ fp ^ "\x00");
              (try Buffer.add_string buf (read_file fp) with Sys_error _ -> ())
            end)
          (List.sort String.compare (collect_lib_files dir)))
      (Filename.dirname filename :: lib_dirs);
    let flags =
      (if !stdlib_source then ["stdlib-source"] else [])
      @ (if !cap_strict then ["capstrict"] else [])
      @ grants_cas_tag ()
      @ (if test_mode then ["test"] else [])
      @ (if is_js then ["js"] else []) in
    Some (March_cas.Cas.compilation_hash
            ("src:" ^ Digest.to_hex (Digest.string (Buffer.contents buf)))
            ~target:"capcheck" ~flags)
  with Sys_error _ | Unix.Unix_error _ | Failure _ -> None

(* The interpreter, --jit and `march test`: run the TIR-side checks before
   the program runs; print what they find; exit 1 on a violation.  A clean
   verdict is cached (above).  A [cap_unchecked] warning is printed every run
   and never cached. *)
let run_interp_cap_checks ~(input : March_driver.Cap_static.input) ~test_mode ~is_js =
  let src = input.March_driver.Cap_static.src
  and filename = input.March_driver.Cap_static.filename
  and read_file = input.March_driver.Cap_static.read_file in
  let key = interp_cap_cache_key ~src ~filename ~is_js ~test_mode in
  let store = lazy (March_cas.Cas.create ~project_root:(Sys.getcwd ()) ()) in
  let hit =
    match key with
    | Some ch ->
      (try March_cas.Cas.lookup_artifact (Lazy.force store) ch <> None
       with Sys_error _ | Unix.Unix_error _ -> false)
    | None -> false in
  if not hit then begin
    let fs =
      cap_findings_of input
        (March_driver.Cap_static.check_program ~test_mode ~opt:!opt_enabled ~is_js input) in
    print_cap_findings ~src ~filename ~read_file fs;
    if cap_findings_rejected fs then exit 1;
    match key with
    | Some ch when fs = [] ->
      (try March_cas.Cas.store_artifact (Lazy.force store) ch filename
       with Sys_error _ | Unix.Unix_error _ -> ())
    | _ -> ()
  end

(** Cross-file import resolution — single shared implementation in
    lib/resolver (also used by the REPL and the LSP), so editor
    diagnostics, REPL loads, and forge builds resolve modules identically. *)
(* `--library`: [capture_bare_callback] for the public functions of [files]
   (the package's own; a dependency loaded from MARCH_LIB_PATH is not). *)
let set_library_lint files =
  March_typecheck.Capture.lint_bare_callbacks :=
    if not !library then None
    else
      let own = List.map Fix_verify.realpath files in
      let memo = Hashtbl.create 64 in
      Some (fun f ->
          match Hashtbl.find_opt memo f with
          | Some b -> b
          | None ->
            let b = List.mem f files || List.mem (Fix_verify.realpath f) own in
            Hashtbl.replace memo f b;
            b)

let resolve_imports ?session ~on_warning ~source_file m =
  (* A `--test` build is strict about discovered files that fail to parse:
     see Resolver.resolve_imports's [strict_parse] doc. *)
  March_resolver.Resolver.resolve_imports ~strict_parse:!do_test ?session ~on_warning
    ~source_file m

(** Format [filename]: [Some (changed, formatted)], or [None] when the
    formatter's output does not parse back to the same program (a formatter
    bug).  [None] has already been reported; the caller must not write
    anything.  Exits on a source that does not parse. *)
let fmt_file filename =
  let src = read_file filename in
  let refuse why =
    Printf.eprintf
      "march fmt: %s: not formatted: %s. This is a formatter bug; the file \
       was left unchanged.\n%!" filename why;
    None
  in
  match
    March_format.Format.format_source_result ~filename
      ~stuck:"Parse error (cannot format)" src
  with
  | exception e -> refuse ("the formatter raised " ^ Printexc.to_string e)
  | Error diags ->
    List.iter (fun d ->
      Printf.eprintf "%s\n"
        (March_errors.Errors.render_diagnostic ~src ~filename d)) diags;
    exit 1
  | Ok formatted ->
    (* The round-trip check (#1174, #1175): never write output that does not
       re-parse to the same AST as the input. *)
    match March_format.Format.verify_format ~filename ~src formatted with
    | Ok () -> Some (formatted <> src, formatted)
    | Error why -> refuse why

(** Collect all .march files under a directory recursively.
    Tolerant of unreadable entries: a permission-denied subdirectory (whose
    [Sys.readdir] raises) or an entry we cannot [Sys.is_directory]-stat (e.g. a
    dangling symlink) is skipped rather than aborting the whole walk, dotfiles
    and macOS AppleDouble junk ("._x.march") are skipped, and a symbolic link
    back to a directory on the current path is not entered again.  It is
    [March_resolver.Resolver.collect_lib_files], in sorted walk order. *)
let march_files_in dir = List.rev (collect_lib_files dir)

(* Dependency grants (ocap phase 6): load the grants file named by
   `--dep-grants FILE`, else by MARCH_DEP_GRANTS, once per process and before
   anything type-checks.  With neither set nothing is read and the active set
   stays empty, so every pass that reads it is the identity.  An invalid file
   is a one-line error and exit 1, not an exception. *)
(* `--grant SCOPES`: MARCH_GRANT for this run, marked as given by the flag
   (MARCH_GRANT_FROM_FLAG) so a launch error names `--grant`, not the
   variable the user never set (cap_launch_fail in lib/eval/eval_builtins.ml
   and march_cap_launch_fail in runtime/march_runtime.c). *)
let set_grant_flag (scopes : string) : unit =
  Unix.putenv "MARCH_GRANT" scopes;
  Unix.putenv "MARCH_GRANT_FROM_FLAG" "1"

let install_dep_grants ?flag () =
  let module G = March_caps.Dep_grants in
  match G.load_file ?flag () with
  | Ok (gs, edges) -> G.set_active ~edges gs
  | Error (msg, line) ->
    let file =
      match flag with
      | Some f -> f
      | None -> Option.value (Sys.getenv_opt G.env_var) ~default:""
    in
    Printf.eprintf "march: invalid dependency grants file %s%s: %s\n" file
      (match line with Some n -> ":" ^ string_of_int n | None -> "")
      msg;
    exit 1

(* Peel `--dep-grants FILE` (or `--dep-grants=FILE`) off a subcommand's
   arguments: the subcommands that parse their own argv (check, caps, test,
   repl) take it too.  The last one given wins. *)
let peel_dep_grants (args : string list) : string option * string list =
  let flag = ref None in
  let pre = "--dep-grants=" in
  let np = String.length pre in
  let rec go acc = function
    | [] -> List.rev acc
    | "--dep-grants" :: v :: rest -> flag := Some v; go acc rest
    | [ "--dep-grants" ] ->
      prerr_endline "march: --dep-grants needs a file argument"; exit 2
    | a :: rest when String.length a > np && String.sub a 0 np = pre ->
      flag := Some (String.sub a np (String.length a - np)); go acc rest
    | a :: rest -> go (a :: acc) rest
  in
  let rest = go [] args in
  (!flag, rest)

(** The test build's dispatch wrappers ([Io_ops_gen.dispatch_wrappers_source]),
    parsed and desugared: appended to the program (compiled, JS) or to the
    JIT's precompiled stdlib.  Their spans name the file ["<cap-dispatch>"],
    which may name the stdlib-only mock registry builtins. *)
let cap_dispatch_decls () : March_ast.Ast.decl list =
  let src = March_typecheck.Io_ops_gen.dispatch_wrappers_source () in
  let lexbuf = Lexing.from_string src in
  lexbuf.Lexing.lex_curr_p <-
    { lexbuf.Lexing.lex_curr_p with
      Lexing.pos_fname = March_typecheck.Typecheck_builtins.cap_dispatch_file };
  let m = March_parser.Parse.module_of_lexbuf lexbuf in
  (March_desugar.Desugar.desugar_module m).March_ast.Ast.mod_decls

(** A test build (ocap phase 7): `mock` blocks type-check, and the
    interpreter intercepts the operations a mock can take over
    ([Eval_runtime.mock_ops], from the same dictionaries the compiled test
    build's dispatch wrappers are generated from). *)
let enable_test_build () =
  March_typecheck.Typecheck.test_build := true;
  let module G = March_typecheck.Io_ops_gen in
  let module TT = March_typecheck.Typecheck_types in
  if Hashtbl.length March_eval.Eval_runtime.mock_ops = 0 then
    List.iter
      (fun (op, cap) ->
         match List.assoc_opt op (G.dict_fields cap) with
         | None -> ()
         | Some fty ->
           let shape =
             match fty with
             | TT.TCon ("Option", [ TT.TArrow (TT.TTuple [], _) ]) -> March_eval.Eval_runtime.Mock_unit
             | TT.TCon ("Option", [ TT.TArrow _ ]) -> March_eval.Eval_runtime.Mock_args
             | _ -> March_eval.Eval_runtime.Mock_value
           in
           Hashtbl.replace March_eval.Eval_runtime.mock_ops op
             { March_eval.Eval_runtime.mo_kind = cap;
               mo_target = March_caps.Mock_target.of_op cap op; mo_shape = shape })
      March_typecheck.Typecheck_builtins.builtin_cap_table

(* The refinement passes, in the one order every checking path runs them:
   [compile] (`--check`, `--check-json`, a build), [run_test_cmd] and
   [run_check_cmd] (`march check`, so `forge build` / `forge check` on a
   library).  Before 2026-12-20 the first two each had their own copy and
   `march check` ran none of them, so a library with a refinement error built
   clean and failed only in a consumer's build (todo
   2026-12-16-march-check-runs-no-refinement-checks).

   The hooks run the callers' report printers at the points they always ran:
   [after_refine] once [Refine_check] has filled the obligation ledger,
   [after_safety] after division and overflow safety (whose obligations join
   it), [after_panic] after the panic surface; the suggestion probes go there,
   since each refills the per-call-site verdict index from a hypothesis module
   and [Panic_surface_by_proof] must read the program's own.  Ends by
   reaping the solver. *)
let run_refine_passes ?audit ?reflect_certs ?skip_stdlib_bodies ?(after_refine = ignore)
    ?(after_safety = ignore) ?(after_panic = ignore) ~stdlib_decls ~pre_desugar_decls ~type_map
    ~filename ~user_files errors desugared =
  (* --termination-report demands every recursive SCC of user code (design
     §9); otherwise only an `@[decreases]` one is checked (D2). *)
  March_refinecheck.Refine_term.check_all := !termination_report;
  (* Phase 5: metric inference (§3.5) only under the report or
     --refine-infer; a plain --check never infers. *)
  March_refinecheck.Refine_term.infer :=
    !termination_report || !refine_infer || !refine_infer_json || !refine_infer_apply || !refine_infer_diff;
  Schema_migration.load_baseline ~filename;
  March_refinecheck.Refine_check.check_module ~measure_axioms:!measure_axioms
    ~stdlib_files:(stdlib_span_files stdlib_decls)
    ?audit ?reflect_certs ~pre_desugar_decls ~type_map ?skip_stdlib_bodies
    errors desugared;
  after_refine ();
  (* Division- and overflow-safety: Z3-backed checks for `cap no_panic` modules. *)
  March_refinecheck.Division_safety.check_module errors desugared;
  March_refinecheck.Overflow_safety.check_module ~type_map errors desugared;
  after_safety ();
  (* Panic-surface-by-proof: the `cap no_panic` names that carry a real
     refinement contract are admitted when their call site's PRECONDITION was
     actually discharged, rather than banned by name.  It must run after
     [Refine_check.check_module] has populated the per-call-site verdict index
     (and after [Division_safety], which only adds to it); inside the
     typechecker, where the syntactic ban lives, that index does not exist
     yet.  And before any suggestion probe ([after_panic]): every probe
     refills the index from a HYPOTHESIS module, and reading a speculative
     contract's verdicts as the program's flipped `cap no_panic` both ways. *)
  March_refinecheck.Panic_surface_by_proof.check_module errors desugared;
  after_panic ();
  (* Cap-infer: emit hints at call sites missing a `needs` declaration. *)
  March_refinecheck.Cap_infer.check_module errors desugared;
  (* A promoted call-site failure (a requirement the enclosing function
     propagates without declaring) ends in the signature to write, not the
     panic to fear: infer the precondition that discharges it and attach it as
     a machine-applicable fix. Costs nothing when nothing was promoted, and
     must run LAST among the refinement passes for the same reason the
     suggestion printers do: every probe refills the per-call-site verdict
     index from a hypothesis module. Before [shutdown]: the probes need the
     solver. *)
  March_refinecheck.Precond_infer.attach_promoted_fixes errors desugared;
  report_z3 errors ~filename ~user_files;
  (* Solving scope ends here: reap the shared z3 child now rather than
     holding an idle solver process for the rest of the run.  A later pass
     that needs one (--check-migration) lazily respawns it. *)
  March_refine.Refine.shutdown ()

(** Run the test subcommand and exit.
    Discovers test files, parses/typechecks them, and runs all test blocks.
    Usage: march test [--verbose|-v] [--filter=pattern] [file...] *)
let run_test_cmd args =
  let verbose  = ref false in
  let filter   = ref "" in
  let coverage = ref false in
  let targets  = ref [] in
  let rec parse_args = function
    | [] -> ()
    | a :: rest when a = "--verbose" || a = "-v" -> verbose := true; parse_args rest
    | a :: rest when a = "--coverage" -> coverage := true; parse_args rest
    | a :: rest when String.length a > 9 && String.sub a 0 9 = "--filter=" ->
      filter := String.sub a 9 (String.length a - 9); parse_args rest
    | a :: rest when String.length a > 7 && String.sub a 0 7 = "--seed=" ->
      Unix.putenv "MARCH_PROP_SEED" (String.sub a 7 (String.length a - 7)); parse_args rest
    | a :: rest when a = "--skip-properties" ->
      Unix.putenv "MARCH_SKIP_PROPERTIES" "1"; parse_args rest
    (* --ffi-c/--ffi-input/--ffi-link/--ffi-so take their value as the next token, matching
       the Arg.String convention used by the generic (non-test) CLI path. *)
    | "--ffi-c" :: v :: rest -> ffi_c_files := v :: !ffi_c_files; parse_args rest
    | "--ffi-input" :: v :: rest -> ffi_inputs := v :: !ffi_inputs; parse_args rest
    | "--ffi-link" :: v :: rest -> ffi_link_flags := v :: !ffi_link_flags; parse_args rest
    | "--ffi-so" :: v :: rest -> March_eval.Eval.ffi_shim_so := Some v; parse_args rest
    (* --grant SCOPES narrows each test file's launch authority, as
       MARCH_GRANT does (ocap phase 4). *)
    | "--grant" :: v :: rest -> set_grant_flag v; parse_args rest
    | a :: rest -> targets := a :: !targets; parse_args rest
  in
  parse_args args;
  enable_test_build ();
  let targets = List.rev !targets in
  (* Same FFI wiring the plain interpreter path uses (setup_interpreter_ffi),
     so tests that call into forge.toml [ffi] shims (e.g. depot's sqlite
     shim) can resolve march runtime symbols under `march test`. *)
  setup_interpreter_ffi ();
  (* If no explicit files given, auto-discover test/test_*.march and test/*_test.march *)
  let files =
    if targets <> [] then targets
    else begin
      let test_dir = "test" in
      if not (Sys.file_exists test_dir) then []
      else
        (* Skip an unreadable test/ (permission-denied) the same way we skip a
           missing one, rather than crashing on the [Sys.readdir]. *)
        let entries =
          List.sort compare
            (Array.to_list (try Sys.readdir test_dir with Sys_error _ -> [||])) in
        List.filter_map (fun name ->
          if (String.length name > 6 && String.sub name 0 5 = "test_"
              && Filename.check_suffix name ".march")
          || Filename.check_suffix name "_test.march"
          then Some (Filename.concat test_dir name)
          else None
        ) entries
    end
  in
  if files = [] then begin
    Printf.eprintf "march test: no test files found\n";
    Printf.eprintf "  Put test files in test/ named test_*.march or *_test.march\n";
    exit 0
  end;
  let total_files = List.length files in
  let total_tests = ref 0 in
  let total_failed = ref 0 in
  let failed_files = ref [] in
  (* In quiet mode (non-verbose), collect failures across files for end-of-run reporting. *)
  let all_file_failures : (string * (string * string) list) list ref = ref [] in
  List.iter (fun filename ->
    let src =
      try read_file filename
      with Sys_error msg ->
        Printf.eprintf "march test: %s\n" msg; exit 1
    in
    if !verbose then Printf.printf "%s\n%!" filename;
    let module_ast =
      match March_parser.Parse.module_ ~filename ~stuck:"Parse error:" src with
      | Ok m -> m
      | Error diags ->
        List.iter (fun d ->
          Printf.eprintf "\n%s\n"
            (March_errors.Errors.render_diagnostic ~src ~filename d)) diags;
        exit 1
    in
    let desugar_errors = March_errors.Errors.create () in
    Schema_migration.load_derive_baseline ~filename;
    let desugared = March_desugar.Desugar.desugar_module ~errors:desugar_errors module_ast in
    if March_errors.Errors.has_errors desugar_errors then begin
      List.iter (fun (d : March_errors.Errors.diagnostic) ->
          Printf.eprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d)
        ) (March_errors.Errors.sorted desugar_errors);
      exit 1
    end;
    let (resolve_errors, extra_decls, user_files) =
      resolve_imports ~source_file:filename desugared
        ~on_warning:(fun d ->
            Printf.eprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d)) in
    if resolve_errors <> [] then begin
      List.iter (fun e ->
          Printf.eprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file
            (March_resolver.Resolver.diagnostic_of_error e))
        ) resolve_errors;
      exit 1
    end;
    let desugared =
      { desugared with
        March_ast.Ast.mod_decls =
          March_desugar.Desugar.link_program (extra_decls @ desugared.March_ast.Ast.mod_decls) }
    in
    let stdlib_decls =
      March_resolver.Resolver.drop_replaced_stdlib ~decls:extra_decls (load_stdlib ()) in
    if not (is_shipped_stdlib_file filename) then
      check_no_prelude_collision ~stdlib_decls desugared;
    let user_decls = desugared.March_ast.Ast.mod_decls in
    let desugared =
      { desugared with
        March_ast.Ast.mod_decls = stdlib_decls @ user_decls }
    in
    (* This pipeline runs [Panic_surface_by_proof] below, so the typechecker's
       syntactic ban must leave the contracted names to it.  Set BEFORE
       [check_module] — the flag is read during that call. *)
    March_typecheck.Typecheck.proof_based_panic_surface := true;
    (* The capability checks run here as in every other mode (ocap phase 3):
       the typecheck-side ceiling now, the TIR-side ones once the front end
       is clean (below). *)
    March_typecheck.Typecheck.stdlib_source_files := stdlib_span_files stdlib_decls;
    March_typecheck.Typecheck.cap_strict_ceiling := !cap_strict;
    let (errors, type_map, test_tc_env) =
      March_typecheck.Typecheck.check_module_full desugared in
    March_driver.Stdlib_replace.report ~errors ~stdlib_decls ~user_decls;
    (* Phase A1b: discharge refinement-precondition VCs at call sites. *)
    (* NOTE: --refine-audit cannot actually reach this pipeline from the CLI
       today. `march test` is dispatched to [run_test_cmd], whose own
       hand-rolled [parse_args] (just above) treats any token it does not
       recognise as a target FILENAME -- exactly the same pre-existing gap
       `--refine-report` has here. The call below is kept for parity with
       [compile]'s pipeline (so the two never drift if `parse_args` is ever
       taught the flag) but is dead code from the CLI's point of view; see
       task-3-review.md finding 3. *)
    let audit_result = ref [] in
    let reflect_certs = ref None in
    run_refine_passes ~stdlib_decls ~pre_desugar_decls:module_ast.March_ast.Ast.mod_decls ~type_map
      ~filename ~user_files
      ?audit:(if !refine_audit then Some (fun r -> audit_result := r) else None)
      ?reflect_certs:(if (!reflect_report || !law_coverage) && not !termination_report then Some reflect_certs else None)
      ~after_refine:(fun () ->
        if !refine_report then print_refine_report ~filename ~user_files ();
        if !refine_report_sites && not !refine_report_sites_all then
          print_refine_report_sites ~filename ~user_files ();
        if !validate_projections then Session_validate.print module_ast.March_ast.Ast.mod_decls;
        if !guarantees then
          Guarantees.print ~filename ~user_files ~surface:module_ast.March_ast.Ast.mod_decls
            desugared.March_ast.Ast.mod_decls;
        if !termination_report then
          print_termination_report ~filename ~user_files ~type_map desugared;
        if !refine_audit then print_refine_audit ~filename ~user_files !audit_result)
      ~after_safety:(fun () ->
        (* After [Division_safety]: its [Division] obligations are part of the
           listing (and what R4 reads). *)
        if !refine_report_sites_all then print_refine_report_sites_all ~filename ~user_files ();
        if !reflect_deps then print_reflect_deps ~filename ~entry_mod:module_ast.March_ast.Ast.mod_name.March_ast.Ast.txt ~user_files ();
        if !reflect_parity then run_reflect_parity ~filename ~user_files ();
        if !lemma_test then run_lemma_test ~filename ~entry_mod:module_ast.March_ast.Ast.mod_name.March_ast.Ast.txt ();
        if !reflect_report then
          print_reflect_report ~filename ~user_files ~type_map ~certs:!reflect_certs
            ~recheck:(fun () ->
              March_refinecheck.Refine_check.check_module ~measure_axioms:!measure_axioms
                ~stdlib_files:(stdlib_span_files stdlib_decls)
                ~pre_desugar_decls:module_ast.March_ast.Ast.mod_decls ~type_map
                (March_errors.Errors.create ()) desugared)
            desugared;
        if !law_coverage then
          print_law_coverage ~filename ~user_files ~type_map ~certs:!reflect_certs
            ~file_mod:module_ast.March_ast.Ast.mod_name.March_ast.Ast.txt
            ~recheck:(fun () ->
              March_refinecheck.Refine_check.check_module ~measure_axioms:!measure_axioms
                ~stdlib_files:(stdlib_span_files stdlib_decls)
                ~pre_desugar_decls:module_ast.March_ast.Ast.mod_decls ~type_map
                (March_errors.Errors.create ()) desugared)
            desugared)
      errors desugared;
    let diags = March_errors.Errors.sorted errors in
    (* Fatal when the diagnostic points into any file loaded as user code:
       the entry file or imported modules (source dir / MARCH_LIB_PATH). *)
    let is_user_file = user_diag ~filename ~user_files in
    let has_user_errors = List.exists (fun (d : March_errors.Errors.diagnostic) ->
        d.severity = March_errors.Errors.Error && is_user_file d
      ) diags in
    if has_user_errors then begin
      List.iter (fun (d : March_errors.Errors.diagnostic) ->
        if is_user_file d && d.severity = March_errors.Errors.Error then
          Printf.eprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d)
      ) diags;
      exit 1
    end;
    run_interp_cap_checks ~test_mode:true ~is_js:false
      ~input:{ March_driver.Cap_static.desugared; stdlib_decls;
               tc_env = test_tc_env; type_map; src; filename; read_file;
               cap_strict = !cap_strict };
    (* `cap no_alloc` / @[no_alloc] are judged on lowered TIR, which
       `march test` never builds: say so (once) rather than stay silent.  This
       path prints only errors above, so the hint is printed on its own. *)
    (match March_tir.Alloc_contract.interpreter_hint
             (March_tir.Alloc_contract.collect desugared) with
     | Some h when is_user_file h ->
       Printf.eprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file h)
     | Some _ | None -> ());
    let lemma_env =
      March_desugar.Lemma_erase.env_of_decls ~reserved:lemma_reserved desugared.March_ast.Ast.mod_decls
    in
    let desugared = erase_lemmas desugared in
    (* Each file starts from a fresh interpreter runtime: named Vaults (and
       what is stored in them, such as Config values) are process-global, so
       a second file's run of the same doctests would otherwise see the
       first file's counters (`Vault.incr` returned 42, not 6). *)
    March_eval.Eval.reset_scheduler_state ();
    (* Enable coverage tracking for this file's test run. *)
    if !coverage then begin
      March_coverage.Coverage.reset ();
      March_coverage.Coverage.coverage_enabled := true
    end;
    (* Check whether the test source opts into IO capture via @capture_io. *)
    let capture_io =
      let pat = "@capture_io" in
      let n = String.length src and p = String.length pat in
      let rec check i =
        if i + p > n then false
        else if String.sub src i p = pat then true
        else check (i + 1)
      in check 0
    in
    if Capture_oracle.active () then Capture_oracle.install test_tc_env desugared.March_ast.Ast.mod_decls;
    let (n_tests, n_failed, file_failures) =
      if !verbose then
        March_eval.Eval.run_tests ~verbose:true ~filter:!filter ~capture_io desugared
      else
        March_eval.Eval.run_tests ~dot_stream:true ~filter:!filter ~capture_io desugared
    in
    if !coverage then begin
      March_coverage.Coverage.coverage_enabled := false;
      March_coverage.Coverage.report_summary ~target_file:filename desugared ()
    end;
    total_tests  := !total_tests + n_tests;
    total_failed := !total_failed + n_failed;
    if n_failed > 0 then begin
      failed_files := filename :: !failed_files;
      if not !verbose then
        all_file_failures := (filename, file_failures) :: !all_file_failures
    end;
    (* Run doctests extracted from fn_doc fields *)
    let parse_expr src =
      (* Wrap in `do ... end` so a doctest chaining a `let` line into a
         following statement (see March_doctest.Doctest.extract) parses as
         a block body; a single bare expression degenerates to itself. *)
      let wrapped = "do\n" ^ src ^ "\nend" in
      let expr =
        match March_parser.Parse.expr wrapped with
        | Ok e -> e
        | Error (d :: _)
          when d.March_errors.Errors.code
               = March_parser.Parse.code_parse_error ->
          failwith ("doctest parse error: " ^ d.March_errors.Errors.message)
        | Error _ ->
          failwith ("doctest parse error in: " ^ src)
      in
      let expr = March_desugar.Desugar.desugar_expr expr in
      if March_ast.Calls.exists_subexpr
           (function
            | March_ast.Ast.EApp (March_ast.Ast.EVar name, _, _) ->
              Option.is_some (March_ast.Vault_dispatch.operation name.txt)
            | _ -> false) expr
      then
        ignore (March_typecheck.Typecheck.infer_expr
          { test_tc_env with errors = March_errors.Errors.create () } expr);
      March_desugar.Lemma_erase.erase_expr lemma_env expr
    in
    (* Whose doctests run.  A project's test file runs the doctests of the
       project's own code (the file itself, its lib/, its dependencies), not
       the stdlib's ~2,400: those ran once per test file, in the file's
       scope.  The stdlib's doctests still run from the stdlib's own files:
       a test file under test/stdlib/ beside the stdlib, or a stdlib file. *)
    let keep_file =
      let module B = March_typecheck.Typecheck_builtins in
      if B.file_is_stdlib filename || B.file_is_stdlib_test filename
      then fun _ -> true
      else fun f -> not (B.file_is_stdlib f)
    in
    let (dt_total, dt_failed, dt_failures) =
      if !verbose then
        March_eval.Eval.run_doctests ~verbose:true ~filter:!filter ~keep_file ~parse_expr desugared
      else
        March_eval.Eval.run_doctests ~quiet:true ~filter:!filter ~keep_file ~parse_expr desugared
    in
    total_tests  := !total_tests + dt_total;
    total_failed := !total_failed + dt_failed;
    if dt_failed > 0 then begin
      if not (List.mem filename !failed_files) then
        failed_files := filename :: !failed_files;
      if not !verbose then
        all_file_failures := (filename, dt_failures) :: !all_file_failures
    end
  ) files;
  (* End the dot line after all files *)
  if not !verbose then Printf.printf "\n%!";
  (* Print collected failure details grouped by file. *)
  if not !verbose && !all_file_failures <> [] then begin
    List.iter (fun (filename, failures) ->
      Printf.printf "%s\n" filename;
      List.iter (fun (name, msg) ->
        Printf.printf "  FAIL: \"%s\"\n%s\n\n" name
          (March_eval.Eval.indent_lines "    " msg)
      ) failures
    ) (List.rev !all_file_failures)
  end;
  let n_failed_files = List.length !failed_files in
  if n_failed_files = 0 then
    Printf.printf "=== %d file%s, %d test%s passed ===\n%!"
      total_files (if total_files = 1 then "" else "s")
      !total_tests (if !total_tests = 1 then "" else "s")
  else
    Printf.printf "=== %d/%d file%s, %d/%d test%s failed ===\n%!"
      n_failed_files total_files (if total_files = 1 then "" else "s")
      !total_failed !total_tests (if !total_tests = 1 then "" else "s");
  if !total_failed > 0 then exit 1
  else exit 0

(** Run the fmt subcommand and exit. *)
let run_fmt args =
  (* Parse flags and collect targets *)
  let check_mode = ref false in
  let stdin_mode = ref false in
  let targets    = ref [] in
  List.iter (fun a ->
    if a = "--check" then check_mode := true
    else if a = "--stdin" then stdin_mode := true
    else targets := a :: !targets
  ) args;
  (* --stdin: read from stdin, format, write to stdout *)
  if !stdin_mode then begin
    let buf = Buffer.create 4096 in
    (try while true do Buffer.add_char buf (input_char stdin) done
     with End_of_file -> ());
    let src = Buffer.contents buf in
    let filename = match !targets with f :: _ -> f | [] -> "<stdin>" in
    (* Unparseable input is echoed unchanged (exit 0), as before.  Output
       that fails the round-trip check is a formatter bug: the input is
       echoed so an editor that pipes through this loses nothing, and the
       exit code says it was not formatted. *)
    (match March_format.Format.format_source_result ~filename src with
     | exception _ | Error _ -> print_string src; exit 0
     | Ok formatted ->
       match March_format.Format.verify_format ~filename ~src formatted with
       | Ok () -> print_string formatted; exit 0
       | Error why ->
         print_string src;
         Printf.eprintf
           "march fmt: %s: not formatted: %s. This is a formatter bug; the \
            input is printed unchanged.\n%!" filename why;
         exit 1)
  end;
  let targets = List.rev !targets in
  let files = List.concat_map (fun target ->
    if target = "." || (Sys.file_exists target && Sys.is_directory target) then
      march_files_in target
    else
      [target]
  ) targets in
  if files = [] then begin
    Printf.eprintf "march fmt: no files specified\n"; exit 1
  end;
  let any_changed = ref false in
  let any_refused = ref false in
  List.iter (fun f ->
    match fmt_file f with
    | None -> any_refused := true
    | Some (changed, formatted) ->
      if !check_mode then begin
        if changed then begin
          Printf.eprintf "%s: not formatted\n" f;
          any_changed := true
        end
      end else begin
        if changed then begin
          write_file f formatted;
          Printf.printf "formatted %s\n%!" f
        end
      end
  ) files;
  if !any_refused || (!check_mode && !any_changed) then exit 1
  else exit 0


(* ------------------------------------------------------------------ *)
(* File compiler                                                       *)
(* ------------------------------------------------------------------ *)

(* Exit code for "the compile pipeline (Lower -> Perceus/Opt -> Llvm_emit)
   raised an uncaught OCaml exception on a program that already typechecked
   cleanly" — i.e. an internal compiler bug, not a diagnosed user error.
   Distinct from the exit codes already in use elsewhere in this file:
     0 = success, 1 = diagnosed error (parse/typecheck/user), 2 = usage/CLI
   error.  3 is otherwise unused; picked here and documented so callers
   (notably the differential oracle, test/test_properties.ml) can treat it
   as an unambiguous "compiler crashed" signal instead of sniffing stderr
   text. See specs/2026-07-04-differential-oracle-design.md §4.1: a survey
   of lib/tir/*.ml's ~33 failwith/assert-false sites (Oracle Task 2) found
   NONE are a deliberate "typechecked but not lowerable yet" marker — every
   site is an internal-invariant check (the typechecker/desugarer should
   have prevented reaching that state) or closed-set exhaustiveness (e.g.
   operator-name tables). There is no genuine "unsupported construct"
   category to signal separately; anything that reaches here is a bug. *)
let internal_compiler_error_exit_code = 3


(** [contract_attr_fix ~src ~filename ~read_file decl_span attr] is the
    [--report-contracts] fix that attaches [attr] (e.g. [@[no_alloc]]) to the
    function whose [DFn] span is [decl_span] (it starts at the [fn]/[pfn]
    keyword, never at a leading [doc] or attribute).

    The only position an attribute is legal in is IMMEDIATELY before the
    [fn] keyword: after a [doc] string, after any other attributes
    ([decl: DOC STRING attrs fn_decl] in lib/parser/parser.mly; the reverse
    order is a parse error).  A line inserted above the declaration line is
    exactly that position when the [fn] keyword starts its own line, which
    is also where hand-written stdlib code puts it: below the leading [--]
    comment block and below the [doc] string (e.g. stdlib/array.march's
    [@[assume]]s).  When the [fn] line is NOT blank before the keyword --
    [doc "..." fn f], or an attribute on the same line -- the line above is
    the wrong side of the [doc], so the attribute goes inline, just before
    [fn], as a one-line [FReplace] of the empty span there.

    The source line is read from [src], or from [read_file decl_span.file]
    for a declaration in a sibling file pulled in via [MARCH_LIB_PATH]. *)
let contract_attr_fix ~src ~filename ~read_file
    (decl : March_ast.Ast.span) (attr : string) : March_errors.Errors.fix_kind =
  let file_src =
    if decl.March_ast.Ast.file = filename || decl.March_ast.Ast.file = "" then src
    else (try read_file decl.March_ast.Ast.file with Sys_error _ -> src)
  in
  let idx = decl.March_ast.Ast.start_line - 1 in
  let col = decl.March_ast.Ast.start_col in
  let line =
    if idx < 0 then None
    else List.nth_opt (String.split_on_char '\n' file_src) idx in
  let above indent =
    March_errors.Errors.FInsert {
      after_line = decl.March_ast.Ast.start_line - 1; text = indent ^ attr } in
  match line with
  | Some l when col <= String.length l ->
    let prefix = String.sub l 0 col in
    if String.for_all (fun c -> c = ' ' || c = '\t') prefix then above prefix
    else
      March_errors.Errors.FReplace {
        span = { decl with March_ast.Ast.end_line = decl.March_ast.Ast.start_line;
                           end_col = col };
        text = attr ^ " " }
  | _ -> above (String.make (max 0 col) ' ')

(** Protocol evolution inputs (build step 9), read before anything is
    desugared: every `--protocol-baseline` file, registered under its
    protocol's name for [Desugar_endpoints.expand] (and digested for the CAS
    key), and, from the `--topology` digest, the protocols the app's topology
    uses, whose unlabelled steps are warnings (D25).  A digest that does not
    read is left for the `--topology` handling below to report. *)
let load_protocol_inputs () =
  let module E = March_desugar.Desugar_endpoints in
  let contents =
    List.map (fun path ->
        let text =
          try read_file path
          with Sys_error m -> Printf.eprintf "error: --protocol-baseline: %s\n" m; exit 1
        in
        (match E.baseline_of_string text with
         | Ok b -> Hashtbl.replace E.baselines b.E.current.E.v_proto b
         | Error m -> Printf.eprintf "error: --protocol-baseline %s: %s\n" path m; exit 1);
        text)
      (List.rev !protocol_baselines)
  in
  if contents <> [] then
    protocol_baseline_tag :=
      Some (Digest.to_hex (Digest.string (String.concat "\000" (List.sort String.compare contents))));
  match !topology_file with
  | None -> ()
  | Some path ->
    (match March_forge.Topology.read_digest path with
     | Error _ -> ()
     | Ok t -> E.topology_protocols := March_forge.Topology.protocols_used t)

(** --emit-protocols: write each expanded protocol's next baseline. *)
let emit_protocols () =
  match !emit_protocols_dir with
  | None -> ()
  | Some dir ->
    let module E = March_desugar.Desugar_endpoints in
    let rec mkdir_p d =
      if d <> "" && d <> "." && d <> "/" && not (Sys.file_exists d) then begin
        mkdir_p (Filename.dirname d);
        (try Sys.mkdir d 0o755 with Sys_error _ -> ())
      end
    in
    mkdir_p dir;
    let in_stdlib file =
      let n = String.length file in
      let rec has i = i + 7 <= n && (String.sub file i 7 = "stdlib/" || has (i + 1)) in
      has 0
    in
    Hashtbl.iter (fun name (v, file) ->
        if not (in_stdlib file) then begin
        let path = Filename.concat dir (name ^ ".json") in
        let body = E.emit_file v in
        let unchanged = try read_file path = body with Sys_error _ -> false in
        if not unchanged then begin
          let tmp = path ^ ".tmp" in
          let oc = open_out_bin tmp in
          output_string oc body;
          close_out oc;
          Sys.rename tmp path
        end
        end)
      E.emitted

(* --dump-impl-hashes: one line per hashed post-TIR definition, sorted by
   symbol, written to [basename ^ ".hashes"]: symbol, impl_hash, sig_hash,
   logic_hash (the last from the refinement check's reflection state).  Reuses the hashed_def fields
   the CAS already computed (hd_impl_hash is the transitive Merkle root that
   keys the artifact cache; hd_sig_hash the signature-only hash); it computes
   no new hash, so the dump is exactly what the cache key is built from.
   Type definitions are listed too, prefixed `type:`, since their hashes fold
   into every function that mentions them. *)
let write_impl_hashes basename (h_sccs : March_cas.Pipeline.hashed_scc list) =
  let name_of (hd : March_cas.Cas.hashed_def) =
    match hd.March_cas.Cas.hd_def with
    | March_cas.Cas.FnDef fd -> fd.March_tir.Tir.fn_name
    | March_cas.Cas.TypeDef (March_tir.Tir.TDVariant (n, _))
    | March_cas.Cas.TypeDef (March_tir.Tir.TDRecord (n, _))
    | March_cas.Cas.TypeDef (March_tir.Tir.TDClosure (n, _)) -> "type:" ^ n
  in
  let lines = List.concat_map (function
      | March_cas.Pipeline.HSingle { hs_hdef } -> [ hs_hdef ]
      | March_cas.Pipeline.HGroup { hg_hdefs; _ } -> hg_hdefs) h_sccs
    |> List.map (fun (hd : March_cas.Cas.hashed_def) ->
        (* Fourth column (reflection §7.2, I9): the D17 logic hash of the
           function's reflected definition, `-` for an unreflected one (and
           for a type).  A body edit to a reflected function changes it even
           when sig_hash is unchanged; hot reload refuses such a patch. *)
        let logic =
          match hd.March_cas.Cas.hd_def with
          | March_cas.Cas.FnDef fd ->
            Option.value ~default:"-"
              (March_refinecheck.Reflect_state.logic_hash_of_name fd.March_tir.Tir.fn_name)
          | March_cas.Cas.TypeDef _ -> "-"
        in
        Printf.sprintf "%s\t%s\t%s\t%s" (name_of hd)
          hd.March_cas.Cas.hd_impl_hash hd.March_cas.Cas.hd_sig_hash logic)
    |> List.sort compare in
  let path = basename ^ ".hashes" in
  let oc = open_out path in
  List.iter (fun l -> output_string oc l; output_char oc '\n') lines;
  close_out oc

(* ── Depend-mode source key (observability plan B7.2) ─────────────────────

   The source-level cache key used to hash every `.march` file in the entry's
   directory and every MARCH_LIB_PATH directory, because the resolver may
   auto-discover any of them.  So editing an UNRELATED sibling (one the build
   never loads) was a miss.  ccache's depend mode, adapted: after a
   successful run, record the load set the resolver actually produced
   ([resolve_imports]'s [user_files]); on the next run, if that record is
   still valid, key on the entry + stdlib + exactly those files.

   "Still valid" must mean "the resolver would load the same set", or a hit
   is stale.  The resolver keeps a discovered module iff it is reachable by
   name from kept sources or carries a global-effect declaration
   (Resolver.keep), so the record is valid only when
   - the walked directories are the same, and no `.march` file appeared in
     any of them (a new sibling can become reachable);
   - every recorded load-set file still exists;
   - every recorded NON-loaded sibling whose bytes changed still parses, has
     no global-effect declaration, and is reached by no seed of the entry or
     a loaded file (Resolver.seed_reaches: its module name, or a type or
     constructor name that source does not define itself): i.e. the
     resolver would prune it again.
   Anything else falls back to today's full-directory key. *)

let loadset_version = "march-loadset v1"

let realpath_or p = try Unix.realpath p with Unix.Unix_error _ -> p

let read_opt path =
  try
    let ic = open_in_bin path in
    let s = really_input_string ic (in_channel_length ic) in
    close_in ic; Some s
  with Sys_error _ -> None

let loadset_path ~store_root ~entry_real ~walked =
  Printf.sprintf "%s/loadsets/%s" store_root
    (Digest.to_hex (Digest.string (String.concat "\x00" (entry_real :: walked))))

(* The depend-mode digest: the entry path as written + its bytes + stdlib
   digest + each loaded file's path and bytes, in sorted order.  [None] if a
   listed file cannot be read.

   The entry path is part of it, SPELLED AS GIVEN on the command line,
   because that spelling is what a build embeds: a `--test` failure report
   names the file, a runtime panic its location, a replayed diagnostic its
   path.  Without it the same source compiled as `/a/m.march` and then as
   `/b/m.march` was served the first binary, whose reports named /a
   (specs/progress/2026-11-07-cas-key-omits-entry-path.md).  The spelling,
   not the realpath: two projects that both build `m.march` from their own
   directory embed the same text and still share an artifact (B7.3), while
   `m.march` and `/abs/m.march` in one directory embed different text. *)
let depend_digest ~entry_spelling ~src ~stdlib_hash ~(listed : string list) : string option =
  let buf = Buffer.create (64 * 1024) in
  Buffer.add_string buf ("entry:" ^ entry_spelling ^ "\x00");
  Buffer.add_string buf src;
  Buffer.add_string buf stdlib_hash;
  let ok = List.for_all (fun f ->
      match read_opt f with
      | Some b -> Buffer.add_string buf ("\x00" ^ f ^ "\x00"); Buffer.add_string buf b; true
      | None -> false) listed in
  if ok then Some ("dep:" ^ Digest.to_hex (Digest.string (Buffer.contents buf))) else None

(* The loaded files of a run, canonical, without the entry, sorted. *)
let canonical_listed ~entry_real (user_files : string list) =
  List.sort_uniq String.compare
    (List.filter (fun f -> f <> entry_real) (List.map realpath_or user_files))

let write_loadset ~path ~walked ~listed ~unlisted =
  let lines =
    loadset_version
    :: List.map (fun d -> "dir\t" ^ d) walked
    @ List.map (fun f -> "listed\t" ^ f) listed
    @ List.map (fun (f, h) -> "unlisted\t" ^ f ^ "\t" ^ h) unlisted in
  try
    let dir = Filename.dirname path in
    (try Unix.mkdir dir 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
    let tmp = path ^ ".tmp." ^ string_of_int (Unix.getpid ()) in
    Out_channel.with_open_bin tmp (fun oc -> output_string oc (String.concat "\n" lines ^ "\n"));
    Sys.rename tmp path
  with Sys_error _ | Unix.Unix_error _ -> ()

(* [files_in walked]: every `.march` file the resolver would discover. *)
let files_in walked =
  List.concat_map (fun d ->
      List.map realpath_or (March_resolver.Resolver.collect_lib_files d)) walked
  |> List.sort_uniq String.compare

(* The listed files if the record at [path] is still valid (see above). *)
let valid_loadset ~path ~entry_real ~src ~walked : string list option =
  match read_opt path with
  | None -> None
  | Some text ->
    let lines = List.filter (fun l -> l <> "") (String.split_on_char '\n' text) in
    (match lines with
     | v :: rest when v = loadset_version ->
       let fields l = String.split_on_char '\t' l in
       let dirs = List.filter_map (fun l -> match fields l with ["dir"; d] -> Some d | _ -> None) rest in
       let listed = List.filter_map (fun l -> match fields l with ["listed"; f] -> Some f | _ -> None) rest in
       let unlisted = List.filter_map (fun l -> match fields l with ["unlisted"; f; h] -> Some (f, h) | _ -> None) rest in
       let known = entry_real :: listed @ List.map fst unlisted in
       if dirs <> walked then None
       else if List.exists (fun f -> not (List.mem f known)) (files_in walked) then None
       else if List.exists (fun f -> not (Sys.file_exists f)) listed then None
       else begin
         let changed = List.filter_map (fun (f, h) ->
             match read_opt f with
             | None -> None   (* deleted: it was not loaded, so nothing changes *)
             | Some b -> if Digest.to_hex (Digest.string b) = h then None else Some (f, b))
             unlisted in
         if changed = [] then Some listed
         else begin
           (* Each source's own type/ctor names do not reach a same-named
              module (Resolver.seed_reaches); a file that no longer parses
              keeps them all, which only errs toward the full walk. *)
           let seeds =
             List.map (fun (f, t) ->
                 let own_decls =
                   match March_parser.Parse.module_ ~filename:f t with
                   | Ok m -> m.March_ast.Ast.mod_decls
                   | Error _ -> [] in
                 March_resolver.Resolver.ref_seed ~own_decls t)
               ((entry_real, src)
                :: List.filter_map (fun f -> Option.map (fun t -> (f, t)) (read_opt f))
                  listed) in
           let still_pruned (f, b) =
             match March_parser.Parse.module_ ~filename:f b with
             | Error _ -> false
             | Ok m ->
               let decls = m.March_ast.Ast.mod_decls in
               let mod_name = m.March_ast.Ast.mod_name.March_ast.Ast.txt in
               let anchors = March_resolver.Resolver.provided_anchor_names decls in
               not (March_resolver.Resolver.has_global_effect_decl decls)
               && not (List.exists (fun seed ->
                   March_resolver.Resolver.seed_reaches seed ~mod_name ~anchors)
                   seeds)
           in
           if List.for_all still_pruned changed then Some listed else None
         end
       end
     | _ -> None)

(* ------------------------------------------------------------------ *)
(* Cache bypass for checks and reports                                 *)
(* ------------------------------------------------------------------ *)

(* A switch whose whole effect is a check, a report or a side file produced
   WHILE the compiler runs has nothing to put in the cache key: the binary is
   the same with or without it.  But a cache hit skips the code that runs the
   check or prints the report, so a warm cache silently answers "nothing
   found" — the TIR verifier's first MARCH_VERIFY_TIR_LEAKS=1 sweep reported
   leaks for 11 programs instead of 485 because a plain --verify-tir sweep
   had already cached the rest.  Such a run must skip the lookup: the person
   who asked for the check wants it to run.  (A switch that changes the
   emitted program belongs in [codegen_cas_tags]/[build_cas_key] instead.)

   Two cache layers, two lists.  [source_cache_bypass] covers everything:
   the source-level lookup runs before parsing, so a hit there skips the
   typechecker, the refinement passes, the TIR pipeline (where the verifier
   runs) and emission.  [post_tir_cache_bypass] covers only what happens
   AFTER the post-TIR lookup — LLVM emission and clang; everything before it
   has already run by then.

   Each returns the switch that forced the bypass (for MARCH_DEBUG_CASFLAGS)
   or [None].  An env var counts when it is set at all: bypassing on a
   spelling the reader would treat as off costs one uncached compile, never
   a wrong answer.

   Deliberately absent:
   - --timings: timing a cache hit is a real measurement (and how a hit's
     layer is told apart), not a missing report.
   - MARCH_ECHO_CC: a hit runs no clang, so echoing nothing is accurate.
   - MARCH_DEBUG_CASFLAGS: it reports the key and the lookup itself.
   - MARCH_VERIFY_TIR_LEAKS alone: it only refines a verifier that is off
     without MARCH_VERIFY_TIR / --verify-tir (the switch below). *)
let env_set name = Sys.getenv_opt name <> None

let source_cache_bypass () : string option =
  let flags = [
    (* --verify-tir, --verify-tir-rc, MARCH_VERIFY_TIR(_RC); with it on,
       MARCH_VERIFY_TIR_LEAKS adds leak findings. *)
    "--verify-tir", March_tir.Tir_verify.enabled ();
    "--emit-llvm", !emit_llvm;
    "--dump-tir", !dump_tir;
    "--dump-phases", !dump_phases;
    "--dump-provenance", !dump_provenance;
    "--dump-impl-hashes", !dump_impl_hashes;
  ] in
  let envs = [
    "MARCH_DUMP_TXT"; "MARCH_DUMP_CAP_PASSING"; "MARCH_DUMP_CAP_PASSING_FN";
    "MARCH_DUMP_CAP_ROWS"; "MARCH_DUMP_TOPOLOGY_MAIN"; "MARCH_DUMP_DEP_PROVEN";
    "MARCH_TRMC_REPORT"; "MARCH_MONO_REPR_REPORT";
    "MARCH_ALIAS_AUDIT"; "MARCH_REPR_AUDIT";
    "MARCH_DEBUG_PERCEUS"; "MARCH_DEBUG_BORROW"; "MARCH_DEBUG_HANDLER_OWNER";
    "MARCH_DEBUG_TC"; "MARCH_DEBUG_ORDER";
    "MARCH_REFINE_Z3_LOG"; "MARCH_REFINE_Z3_ERRORS";
    (* Test-only (lib/typecheck/typecheck.ml): with it "off" a program the
       scoped-handle check rejects goes through.  A result stored from such
       a run would answer the next normal check of the same source with
       "clean", so the run neither reads nor writes the source-level cache. *)
    "MARCH_CAPTURE_ESCAPE";
    (* The module-order trace (lib/typecheck/typecheck_reorder.ml): a cache
       hit writes no trace. *)
    "MARCH_TC_ORDER_TRACE";
  ] in
  match List.find_opt snd flags with
  | Some (name, _) -> Some name
  | None -> List.find_opt env_set envs

let post_tir_cache_bypass () : string option =
  if !emit_llvm then Some "--emit-llvm"
  else List.find_opt env_set [ "MARCH_REPR_AUDIT" ]

(* Set by the early cache lookup in [compile]: given a successful run's
   [user_files], also store [artifact] (and its diagnostics) under the
   depend-mode key and record the load set for the next run. *)
let depend_store : (user_files:string list -> artifact:string -> diag:string -> unit) option ref =
  ref None

let compile filename =
  Schema_migration.cas_entry := filename;
  let verifying_fix = !fix_verify_source <> None in
  let omitted_fix_reports =
    if verifying_fix && !check_json then begin
      (* The fix verifier compares diagnostic codes. Its caller produces the
         reports, and requesting them here also forces the stdlib walk. *)
      let reports = [ refine_report; refine_report_sites; refine_report_sites_all; reflect_report; law_coverage ] in
      let omitted = List.exists ( ! ) reports in
      List.iter (fun flag -> flag := false) reports;
      omitted
    end else false
  in
  (* Enable backtraces so an internal-error report (below) is actionable
     even without OCAMLRUNPARAM=b. *)
  Printexc.record_backtrace true;
  let is_js_target = parse_target !target_str = March_tir.Llvm_emit.Js in
  let src =
    try read_file (Option.value !fix_verify_source ~default:filename)
    with Sys_error msg ->
      Printf.eprintf "march: %s\n" msg;
      exit 1
  in
  load_protocol_inputs ();
  (* --fmt: format the source file before compiling *)
  if !do_fmt then begin
    match fmt_file filename with
    | None -> exit 1
    | Some (changed, formatted) ->
      if changed then begin
        write_file filename formatted;
        Printf.eprintf "formatted %s\n%!" filename
      end
  end;
  (* Early source-hash CAS: read all input bytes, compute hash, and exit
     before parsing if sources are unchanged since the last successful run.
     This fires for both --check (exit 0) and --compile (copy + exit 0).
     Moving it before the parse+resolve pipeline saves ~0.25s on cache hits. *)
  let early_cas =
    (* An artifact hit exits BEFORE the refinement passes run, so any flag whose
       whole output comes from those passes must suppress the early exit or it
       silently prints nothing on a warm cache — which is exactly how
       --refine-report came to look broken.  Correctness of a diagnostic flag
       beats a cache hit on the run that asked for the diagnostic. *)
    if
      omitted_fix_reports
      (* Patched dependency overlays are not in a source cache key. *)
      || (verifying_fix && Hashtbl.length March_resolver.Resolver.overlays > 0)
      || refine_suggest_active () || !refine_report || !guarantees || !validate_projections || !refine_report_sites || !refine_audit
      || !termination_report || !reflect_report || !refine_report_sites_all
      || !proof_diagnostics || !proof_diagnostics_json || !recheck_proof <> None
      || !proof_trust_probe
      || !reflect_deps || !reflect_parity || !emit_lemma_manifest || !lemma_test || !law_coverage
      || !report_contracts || !why_copies || !why_copies_json
      (* --dump-role-authority prints from inside the typechecker, which a warm
         `check` artifact skips entirely: CI saw an empty report after an
         earlier plain --check of the same source (PR #596). *)
      || !dump_role_authority
      (* --dump-captures prints after the typechecker, which a warm artifact
         skips, for the same reason. *)
      || !dump_captures
      (* --emit-protocols writes a file from the desugared protocols; a warm
         artifact would exit before any protocol is expanded and the baseline
         would silently stop following the source. *)
      || !emit_protocols_dir <> None
    then None
    else if not !do_compile && not !do_check then None
    (* A verifier, dump or audit switch: see [source_cache_bypass]. *)
    else if (match source_cache_bypass () with
        | Some why ->
          if Sys.getenv_opt "MARCH_DEBUG_CASFLAGS" <> None then
            Printf.eprintf "MARCH_CASFLAGS: source cache bypassed (%s)\n%!" why;
          true
        | None -> false)
    then None
    else try
      let stdlib_hash = match stdlib_source_hash ~for_js:is_js_target () with
        | Some (_, h, _) -> h
        | None -> "" in
      let buf = Buffer.create (256 * 1024) in
      Buffer.add_string buf src;
      Buffer.add_string buf stdlib_hash;
      (* Hash every .march file the resolver will load as user code: the
         entry's OWN source directory (siblings are auto-discovered by
         resolve_imports — search_path = source_dir :: lib paths) plus all
         MARCH_LIB_PATH directories.  Omitting the source-dir siblings let a
         cached OK artifact survive edits to an imported sibling module, so
         --check/--compile exited 0 on an ill-typed program without ever
         typechecking it.  The entry file is skipped (its bytes are already
         the first buffer element); realpath comparison so relative/absolute
         spellings of the entry don't double-count or slip through. *)
      let lib_path = try Sys.getenv "MARCH_LIB_PATH" with Not_found -> "" in
      let lib_dirs =
        List.filter (fun d -> d <> "") (String.split_on_char ':' lib_path) in
      let entry_real =
        (try Unix.realpath filename with Unix.Unix_error _ -> filename) in
      (* The entry's path as written is an input too: see [depend_digest]. *)
      Buffer.add_string buf ("\x00entry:" ^ filename ^ "\x00");
      let walked = Filename.dirname filename :: lib_dirs in
      let walk_hash () =
      List.iter (fun dir ->
        let files = List.sort String.compare (collect_lib_files dir) in
        List.iter (fun fp ->
          let fp_real =
            (try Unix.realpath fp with Unix.Unix_error _ -> fp) in
          if fp_real <> entry_real then begin
            Buffer.add_string buf fp;
            (try
              let ic = open_in_bin fp in
              let n  = in_channel_length ic in
              let b  = Bytes.create n in
              really_input ic b 0 n;
              close_in ic;
              Buffer.add_bytes buf b
            with Sys_error _ -> ())
          end
        ) files
      ) walked;
      "src:" ^ Digest.to_hex (Digest.string (Buffer.contents buf)) in
      (* B7.2: key on the previous run's load set when it is still valid
         (see [valid_loadset]); the full walk otherwise. *)
      let ls_path = loadset_path ~store_root:(Sys.getcwd () ^ "/.march/cas")
          ~entry_real ~walked in
      let src_hash, key_mode, key_files =
        let walk () =
          (walk_hash (), "walk",
           List.filter (fun f -> f <> entry_real) (files_in walked)) in
        match valid_loadset ~path:ls_path ~entry_real ~src ~walked with
        | Some listed ->
          (match depend_digest ~entry_spelling:filename ~src ~stdlib_hash ~listed with
           | Some h -> (h, "depend", listed)
           | None -> walk ())
        | None -> walk ()
      in
      (* A7: the inputs of the source-level key, for `march query key` and
         `why-miss`; [record_key] writes them after a successful build. *)
      let capture_key ~target_label ~flags ~ch =
        let module K = March_query.Query.Key in
        key_capture := Some {
            K.target = target_label; flags;
            compiler = Lazy.force March_cas.Cas.compiler_identity;
            (* canonical: the same directory reached through two exe paths
               (an installed march, the dune layout) is one input *)
            runtime_dir = (match March_cas.Cas.resolve_runtime_dir () with
                | Some d -> (try Unix.realpath d with Unix.Unix_error _ -> d)
                | None -> "");
            runtime = March_cas.Cas.runtime_identity ();
            stdlib = stdlib_hash; entry = entry_real; mode = key_mode;
            files = (entry_real, Digest.to_hex (Digest.string src))
                    :: List.map (fun f -> (f, K.digest_file f)) key_files;
            source_key = ch; tir_hash = None; post_key = None }
      in
      let record_key ~listed ~dep_ch =
        (* What the NEXT run keys on: the depend-mode key over this run's
           real load set (B7.2 stores the artifact under it too). *)
        match !key_capture with
        | None -> ()
        | Some k ->
          let module K = March_query.Query.Key in
          let k = { k with K.mode = "depend"; source_key = dep_ch;
                           files = (entry_real, Digest.to_hex (Digest.string src))
                                   :: List.map (fun f -> (f, K.digest_file f)) listed } in
          K.write ~path:(K.path ~store_root:(Sys.getcwd () ^ "/.march/cas")
                           ~entry:k.K.entry ~target:k.K.target) k
      in
      (* After a successful run: store the result under the depend-mode key
         its real load set gives, and record that load set. *)
      let register_depend_store (key_of : string -> string) store =
        depend_store := Some (fun ~user_files ~artifact ~diag ->
            let listed = canonical_listed ~entry_real user_files in
            match depend_digest ~entry_spelling:filename ~src ~stdlib_hash ~listed with
            | None -> ()
            | Some dep_hash ->
              let dep_ch = key_of dep_hash in
              record_key ~listed ~dep_ch;
              March_cas.Cas.store_artifact store dep_ch artifact;
              March_cas.Cas.store_diagnostics store dep_ch diag;
              let unlisted =
                List.filter_map (fun f ->
                    if f = entry_real || List.mem f listed then None
                    else Option.map (fun b -> (f, Digest.to_hex (Digest.string b)))
                        (read_opt f))
                  (files_in walked) in
              write_loadset ~path:ls_path ~walked ~listed ~unlisted)
      in
      let store = March_cas.Cas.create ~project_root:(Sys.getcwd ()) () in
      (* A warnings-only build (an @[no_alloc(warn)] contract, an unused
         binding, ...) used to lose its warnings on a warm cache, and the
         `no_alloc` case was patched by refusing the early exit whenever the
         sources mentioned it.  The compile path now replays the stored
         diagnostics on a hit (Cas.lookup_diagnostics, below), so the bailout
         is gone; --check caches only runs that printed nothing (see the check
         path), so it needs neither.  Runs whose OUTPUT is a report stay
         bypassed entirely, above. *)
      if !do_check then begin
        (* Every flag that changes the verdict is part of the key, or a
           clean run under one setting satisfies the next run under another
           and that run exits 0 silently.  Measured for both:
           - --stdlib-source: a file the stdlib-only builtin gate rejects
             passes under it.
           - --no-cap-strict: the typecheck-side ceiling
             ([Typecheck.cap_strict_ceiling], set below from [cap_strict])
             only runs when it is on, so a program plain `--check` rejects
             passes with the flag.  Same spelling as build_cas_key.
           - --protocol-baseline / --protocol-expand: an expand is refused
             without a baseline, or against one it is not one branch past;
             a clean check with the right baseline satisfied the same check
             without it (forge's test_topology_run found it, 2026-09-28). *)
        let flags =
          (if !stdlib_source then ["stdlib-source"] else [])
          @ z3_cas_tag ()
          @ (if !cap_strict then ["capstrict"] else [])
          (* --library adds warnings: a run without it must not satisfy one with it. *)
          @ (if !library then ["library"] else [])
          @ grants_cas_tag ()
          @ (match !protocol_baseline_tag with Some t -> ["pbase:" ^ t] | None -> [])
          @ Schema_migration.baseline_cas_tag ()
          @ List.map (fun (p, l) -> "pexpand:" ^ p ^ ":" ^ l)
              (List.sort compare !March_desugar.Desugar_endpoints.expand_labels)
          (* --disable-pass: a pass can decide a --check verdict (a capability
             ceiling, a no_alloc contract), so a clean run with every pass on
             must not answer a run with one off.  The compile key folds the
             same tag in [codegen_cas_tags]. *)
          @ (match March_tir.Pass_switch.cas_tag () with Some t -> [t] | None -> []) in
        let ch = March_cas.Cas.compilation_hash src_hash ~target:"check" ~flags in
        (match March_cas.Cas.lookup_artifact store ch with
         | Some _ -> exit 0
         | None -> ());
        register_depend_store
          (fun h -> March_cas.Cas.compilation_hash h ~target:"check" ~flags) store;
        Some (store, ch)
      end else begin (* !do_compile *)
        let target_parsed = parse_target !target_str in
        let target_label  = cas_target_label target_parsed in
        (* Source-level early cache: same key construction as the post-TIR check
           below (build_cas_key), keyed on the source digest instead of the
           module's impl hashes. *)
        let (cas_flags, ch) =
          build_cas_key ~target:target_parsed ~target_label ~src_hash in
        capture_key ~target_label ~flags:cas_flags ~ch;
        (* `march query key|why-miss`: never serve, store or register; the
           answer comes at the post-TIR key, below. *)
        if !query_req <> None then raise Exit;
        register_depend_store
          (fun h -> snd (build_cas_key ~target:target_parsed ~target_label ~src_hash:h))
          store;
        let is_wasm  = March_tir.Llvm_emit.is_wasm_target target_parsed in
        let basename = Filename.remove_extension filename in
        let out_bin  =
          if !output_file <> "" then !output_file
          else if is_wasm then basename ^ ".wasm"
          else if target_parsed = March_tir.Llvm_emit.Js then basename ^ ".mjs"
          else basename
        in
        (match March_cas.Cas.lookup_artifact store ch,
               March_cas.Cas.lookup_diagnostics store ch with
         | Some cached_bin, Some diag_text
           when ((not !compile_so && !hot_reload_prefix = None) || March_cas.Cas.restore_sidecars store ch out_bin)
                && March_cas.Cas.copy_artifact ~src:cached_bin ~dest:out_bin ->
           (* B7.1: print what the compile that produced this artifact
              printed.  No [.diag] record (an entry cached before replay
              existed) falls through as a miss. *)
           prerr_string diag_text;
           (* A --compile-so build's output includes its sidecars
              (.hcr_manifest, .schemas.json): restored with the .so, or the
              hit is a miss. This early exit skips the code that writes
              them. *)
           Printf.eprintf "compiled %s (cached)\n" out_bin;
           exit 0
         (* Stale/missing artifact, no diagnostics record, or failed copy
            → recompile *)
         | _ -> ());
        Some (store, ch)
      end
    with Exit -> None
  in
  (* Per-stage timing: stamp records wall time since just before parsing.
     Enabled by --timings; output goes to stderr so it doesn't mix with
     the compiled binary's stdout. *)
  let t_compile_start = Unix.gettimeofday () in
  let stamp label =
    if !do_timings then
      Printf.eprintf "[timings] %6.3fs  %s\n%!" (Unix.gettimeofday () -. t_compile_start) label
  in
  (* Parse *)
  (* A hard parse failure (unlike a desugar/typecheck error) produces no
     [module_ast] at all — [compile] exits right here, well before the
     --emit-core-ast / --check-json branches further down ever run. Per the
     Global Constraints ("if march produces a parse ... error before
     typecheck is even reached, that's 'reject' too, with those
     diagnostics"), --emit-core-ast must still emit its one JSON document
     to stdout in this case, so it gets its own short-circuit here rather
     than falling through to the plain-text-only exit. There is no AST to
     serialize, so "module" is JSON null. *)
  let emit_core_ast_parse_failure (diags : March_errors.Errors.diagnostic list) =
    if !emit_core_ast_file <> None then begin
      let doc =
        March_dump.Dump.json_obj [
          ("format_version", "3");
          ("verdict", March_dump.Dump.json_string "reject");
          ("diagnostics",
           March_dump.Dump.json_list
             (List.map (March_errors.Errors.render_diagnostic_json ~related:false)
                diags));
          ("module", "null");
          ("schemes", "[]");
          ("instantiations", "[]");
          ("module_caps", "[]");
        ]
      in
      print_string doc
    end
  in
  let module_ast =
    match March_parser.Parse.module_ ~filename src with
    | Ok m -> m
    | Error diags ->
      (* A syntax error stops the compiler before it can check capabilities,
         so the commonest second error (a `main` that prints with no grant)
         only showed up after the syntax was fixed.  Say it now, from the
         text alone: a zero-argument `main` whose body calls `println` /
         `print`, in a file with no `needs IO...` line. *)
      let diags =
        let lines = String.split_on_char '\n' src in
        let indent l =
          let n = String.length l in
          let rec go i = if i < n && l.[i] = ' ' then go (i + 1) else i in go 0 in
        let trimmed l = String.trim l in
        (* [sub] as a call, not the tail of a longer name. *)
        let calls l sub =
          let n = String.length l and m = String.length sub in
          let ident c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                        || (c >= '0' && c <= '9') || c = '_' || c = '.' in
          let rec go i =
            i + m <= n
            && ((String.sub l i m = sub && (i = 0 || not (ident l.[i - 1]))) || go (i + 1)) in
          go 0 in
        let code_of l = match String.index_opt l '-' with
          | Some i when i + 1 < String.length l && l.[i + 1] = '-' -> String.sub l 0 i
          | _ -> l in
        let lines = List.map code_of lines in
        let no_needs = not (List.exists (fun l ->
            String.starts_with ~prefix:"needs IO" (trimmed l)) lines) in
        let rec main_body = function
          | [] -> None
          | l :: rest when String.starts_with ~prefix:"fn main()" (trimmed l) ->
            let ind = indent l in
            let rec take acc = function
              | [] -> List.rev acc
              | x :: _ when trimmed x = "end" && indent x <= ind -> List.rev acc
              | x :: xs -> take (x :: acc) xs in
            Some (l :: take [] rest)
          | _ :: rest -> main_body rest in
        let prints = match main_body lines with
          | Some body -> List.exists (fun l -> calls l "println(" || calls l "print(") body
          | None -> false in
        match diags with
        | d :: rest when no_needs && prints ->
          { d with March_errors.Errors.notes = d.March_errors.Errors.notes @ [
                "After this is fixed, `main` will also need permission to print: add \
                 `needs IO.Console` to the module, and ask for it in `main`, \
                 `fn main() needs IO.Console do`." ] } :: rest
        | _ -> diags in
      (* The fix is shown under the error with the tier it earned. *)
      let diags = Fix_verify.verify_parse ~filename ~src diags in
      List.iter (fun d ->
        Printf.eprintf "%s\n"
          (March_errors.Errors.render_diagnostic ~src ~filename d)) diags;
      emit_core_ast_parse_failure diags;
      (* --check-json: the same NDJSON stream type errors use, so tooling
         sees a syntax error as a diagnostic rather than as "no output".
         Unlike the post-typecheck --check-json exit below this stays exit 1,
         as a parse failure always has. *)
      if !check_json then begin
        List.iter (fun d ->
          print_string (March_errors.Errors.render_diagnostic_json d ^ "\n"))
          diags;
        (* A multi-file run whose entry does not parse checks nothing else:
           hand the other files to one more run (they see this one as a
           module that does not parse, as their own per-file runs did). *)
        match !check_json_files with
        | _ :: (_ :: _ as rest) ->
          flush stdout;
          let args = Array.append (Fix_verify.base_args ~files:!check_json_files)
              (Array.of_list rest) in
          let pid = Unix.create_process Sys.executable_name args
              Unix.stdin Unix.stdout Unix.stderr in
          ignore (Unix.waitpid [] pid)
        | _ -> ()
      end;
      exit 1
  in
  stamp "parse";
  (* Apply .march.spans sidecar remapping if present *)
  let module_ast =
    match March_ast.Span_remap.load_sidecar filename with
    | Some tbl -> March_ast.Span_remap.remap_module tbl module_ast
    | None -> module_ast
  in
  (* Desugar *)
  let desugar_errors = March_errors.Errors.create () in
  (* A hot-reload build carries the live-data check for each state
     migration (M10, Desugar_migrate_check). *)
  March_desugar.Desugar_migrate_check.enabled := Option.is_some !hot_reload_prefix;
  (* A state that only gained fields since the deployed build gets its
     migration derived (M11, Desugar_migrate_derive). *)
  Schema_migration.load_derive_baseline ~filename;
  let desugared = March_desugar.Desugar.desugar_module ~errors:desugar_errors module_ast in
  (* Desugar's diagnostics are not printed here: they join the typechecker's
     below (before cascade suppression), so they are rendered, sorted, put
     in --check-json and suppressed like every other diagnostic (plan §X5). *)
  let has_desugar_errors = March_errors.Errors.has_errors desugar_errors in
  stamp "desugar";
  (* Capture user AST before stdlib injection — used by -dump-phases *)
  let user_ast = desugared in
  (* From the PARSED entry module, not the desugared one: desugaring adds the
     modules `@[endpoints]` / `@[remote]` generate (`Order_Buyer`, `Order_Run`,
     `Order_Msg`, ...) as nested modules too, and those must stay OFF the
     boundary -- a session must finish on the protocol code it formed under
     (D27), and a protocol change ships as a new offer, never as a swap of
     the running endpoint code (test/two_node/protocol_evolve panicked with a
     non-exhaustive match when they were swapped). *)
  (match !hot_reload_prefix with
   | Some p when String.equal p module_ast.March_ast.Ast.mod_name.txt ->
     let rec nested prefix decls =
       List.concat_map (function
           | March_ast.Ast.DMod (n, _, ds, _) ->
             let full = if prefix = "" then n.txt else prefix ^ "." ^ n.txt in
             full :: nested full ds
           | _ -> [])
         decls in
     hr_entry_nested := nested "" module_ast.March_ast.Ast.mod_decls;
     hr_entry_top_level := true
   | _ -> ());
  (* Resolve cross-file imports: find imported .march files, parse and inject *)
  let resolve_warnings = ref [] in
  let (resolve_errors, extra_decls, user_files) =
    resolve_imports ~source_file:filename desugared
      ~on_warning:(fun d -> resolve_warnings := !resolve_warnings @ [ d ]) in
  List.iter (fun d ->
      emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d))
    ) !resolve_warnings;
  List.iter (fun e ->
      emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file
        (March_resolver.Resolver.diagnostic_of_error e)))
    ) resolve_errors;
  let has_resolve_errors = resolve_errors <> [] in
  (* --topology: check the digest against what is loaded and, when the entry
     module has no `main`, generate one (Topology_gen, Desugar_topology). The
     entry module's declarations are flat under its own name; imports arrive
     wrapped in DMod, so an empty prefix qualifies them by their module. *)
  let (desugared, extra_decls, topology_session) =
    match !topology_file with
    | None -> (desugared, extra_decls, None)
    | Some path ->
      (match March_forge.Topology.read_digest path with
       | Error m -> Printf.eprintf "error: --topology: %s\n" m; exit 1
       | Ok topo ->
         let (entry_decls, imports, sess) =
           Topology_gen.prepare ~path ~entry:desugared ~imports:extra_decls
             ~pools:!topology_pools ~foreign_isolated:!topology_isolate_foreign topo
         in
         ({ desugared with March_ast.Ast.mod_decls = entry_decls }, imports, Some (path, sess)))
  in
  let desugared =
    { desugared with
      March_ast.Ast.mod_decls =
        March_desugar.Desugar.link_program (extra_decls @ desugared.March_ast.Ast.mod_decls) }
  in
  (* Snapshot of the user's own decls (entry file + resolved imports) BEFORE
     stdlib gets prepended below.  Used to typecheck against the cached
     stdlib env (see [get_stdlib_tc_env]) instead of re-typechecking stdlib
     from scratch on every invocation — [desugared] itself keeps the stdlib
     prepend it always had, since lowering further down still needs stdlib's
     own bodies physically present (see the comment at the prepend site). *)
  (* Inject the capability-dispatch wrappers in a --test build.  Generated as
     March SOURCE and injected here, before typechecking, so they are checked
     like any other code: the shape leans on Option's niche encoding twice, and
     a wrong decode built directly as TIR would be a silent miscompile.  See
     [Io_ops_gen.dispatch_wrappers_source]. *)
  let desugared =
    if not (cap_mocking ()) then desugared
    else
      { desugared with
        March_ast.Ast.mod_decls = desugared.March_ast.Ast.mod_decls @ cap_dispatch_decls () }
  in
  let user_only_desugared = desugared in
  stamp "resolve-imports";
  (* Inject stdlib declarations before user declarations.
     If MARCH_LIB_PATH provided a module that also ships in the stdlib, defer
     to the external version: strip the stdlib copy so the external one is
     the sole definition. *)
  let stdlib_decls = load_stdlib ~for_js:is_js_target () in
  let stdlib_decls_unshadowed_count = List.length stdlib_decls in
  let entry_mod_name = desugared.March_ast.Ast.mod_name.March_ast.Ast.txt in
  (* The ENTRY module's own name shadows a same-named stdlib module too: its
     declarations live at the top level (not as a DMod in extra_decls), so
     without this a project file like lib/crypto.march (`mod Crypto`)
     coexists with the stdlib Crypto DMod and sibling modules resolve
     `Crypto.foo` against the stdlib copy.

     ...but only when the entry can actually STAND IN for the stdlib module:
     every `M.f` the rest of the stdlib calls must be an `f` the entry
     defines.  A single-file `mod List` or `mod String` cannot: Actor, Map,
     Json and the prelude call `List.head_opt`, `String.last_index_of` and
     the like.  Stripping the stdlib copy left those calls bound to a
     shapes-only lazy load whose bodies never reach lowering, so `--compile`
     died with "body could not be specialized" on a program the interpreter
     runs (specs/lang/types/accept/t126, t127).  In that case keep the stdlib
     module: the two stay distinct, since the entry's declarations are flat
     (unqualified) and desugar's [strip_entry_self_qual] already sends the
     entry's own `List.f` calls to its own `f`, while every other `List.f`
     names the stdlib member. *)
  let entry_shadows_stdlib =
    let rec flatten ds =
      List.concat_map (function
        | March_ast.Ast.DMod (_, _, inner, _) -> flatten inner
        | d -> [d]) ds
    in
    let prefix = entry_mod_name ^ "." in
    let plen = String.length prefix in
    let used = Hashtbl.create 16 in
    List.iter (function
      | March_ast.Ast.DFn (def, _) ->
        List.iter (fun (c : March_ast.Ast.fn_clause) ->
            let exprs =
              c.March_ast.Ast.fc_body
              :: (match c.March_ast.Ast.fc_guard with Some g -> [g] | None -> [])
            in
            List.iter (fun e ->
                List.iter (fun n ->
                    if String.length n > plen && String.sub n 0 plen = prefix then
                      Hashtbl.replace used (String.sub n plen (String.length n - plen)) ())
                  (March_typecheck.Typecheck_types.free_vars_expr [] e))
              exprs)
          def.March_ast.Ast.fn_clauses
      | _ -> ())
      (flatten (List.filter (function
         | March_ast.Ast.DMod (nm, _, _, _) ->
           not (String.equal nm.March_ast.Ast.txt entry_mod_name)
         | _ -> true)
         stdlib_decls));
    let defined = Hashtbl.create 16 in
    List.iter (function
      | March_ast.Ast.DFn (def, _) ->
        Hashtbl.replace defined def.March_ast.Ast.fn_name.March_ast.Ast.txt ()
      | _ -> ())
      desugared.March_ast.Ast.mod_decls;
    Hashtbl.fold (fun f () ok -> ok && Hashtbl.mem defined f) used true
  in
  let extern_mod_names =
    (if entry_shadows_stdlib then [entry_mod_name] else [])
    @ List.filter_map (function
      | March_ast.Ast.DMod (nm, _vis, _decls, _sp) ->
        Some nm.March_ast.Ast.txt
      | _ -> None
    ) extra_decls
  in
  let stdlib_decls =
    if extern_mod_names = [] then stdlib_decls
    else List.filter (function
      | March_ast.Ast.DMod (nm, _vis, _decls, _sp) ->
        not (List.mem nm.March_ast.Ast.txt extern_mod_names)
      | _ -> true
    ) stdlib_decls
  in
  (* Mirrors [run_check_cmd]'s [no_shadowing] guard.  A shadowed stdlib copy
     is stripped above so the user's own definition wins, but that leaves a
     HOLE in the stdlib module set: any unshadowed stdlib module that itself
     depends on the shadowed one now resolves against nothing, and whatever
     that produces (missing bindings, spurious errors) gets swallowed by
     [get_stdlib_tc_env]'s cache — which strips its errors before caching
     (see `{ final_env with errors = March_errors.Errors.create () }`) and,
     worse, would otherwise be REUSED across later runs against unrelated
     projects with no shadowing at all, degrading a valid cache into a
     poisoned one. This is not a cache-freshness problem (the content hash
     already busts correctly per shadow set) — it is that the seed-env
     itself is unsound whenever shadowing occurs, cached or not. So: no
     cache read or write in that case, same from-scratch combined check as
     before this optimization existed. *)
  let no_shadowing =
    List.length stdlib_decls = stdlib_decls_unshadowed_count in
  (* [desugared] is also what gets LOWERED further down (TIR needs stdlib's
     own function bodies too, not just their types, to emit a working
     binary) — so unlike [run_check_cmd] (--check only, no lowering), stdlib
     decls must stay physically present here regardless of the seed-env
     typecheck optimization below. An earlier version of this change also
     skipped this prepend when unshadowed, which silently dropped stdlib
     from what gets lowered and broke every compiled program exercising real
     stdlib internals (confirmed via the full test suite: 24 codegen + 6
     stdlib failures, all "type-incorrect TIR reached codegen" ICEs from
     stdlib functions the user's code called into never being lowered). *)
  if not (is_shipped_stdlib_file filename) then
    check_no_prelude_collision ~stdlib_decls desugared;
  let desugared =
    { desugared with
      March_ast.Ast.mod_decls = stdlib_decls @ desugared.March_ast.Ast.mod_decls }
  in
  stamp "stdlib-load";
  (* The shell's identity table, over the same declarations `march --shell`
     hashes on the client (both see this [desugared]). *)
  if !do_compile && !hot_reload_prefix <> None && not !compile_so then begin
    let decls, _ = March_jit.Shell_ident.of_decls desugared.March_ast.Ast.mod_decls in
    shell_ident_decls := Some decls;
    shell_ident_tag := Some (March_jit.Shell_ident.digest decls)
  end;
  (* source_cas_state = early_cas — the CAS lookup already ran before parse.
     On a cache hit we already exited; if we reach this point it's a miss.
     We still pass the (store, ch) pair forward so the post-clang store fires. *)
  let source_cas_state = early_cas in
  (* Typecheck + capability enforcement (applies to both eval and compile paths).
     Capability enforcement is embedded in check_module via check_module_needs:
       - transitive needs propagation across module imports
       - extern block capability gating
     See also March_effects.Effects.check_capabilities — a thin wrapper over the
     same check, used by tests only. This file does NOT call it. *)
  (* Tell the typechecker which files are stdlib BEFORE checking: Check 1b's
     body scan must not attribute prelude's own capability uses to the entry
     module (prelude is unwrapped into global scope, so its decls ride in the
     entry module's list).  See Typecheck.stdlib_source_files. *)
  March_typecheck.Typecheck.stdlib_source_files := stdlib_span_files stdlib_decls;
  (* A stdlib module checked AS THE ENTRY is the stdlib's when its real path
     is under the root [load_stdlib] read from (registered there through
     [Typecheck_builtins.note_stdlib_root]), or when `--stdlib-source` says
     so explicitly. Not by basename: that exempted a user's own `json.march`
     from the stdlib-only builtin gate. [user_diag_file] tests the entry
     file first, so its diagnostics are still shown. *)
  if !stdlib_source then
    March_typecheck.Typecheck.stdlib_source_files :=
      filename :: !March_typecheck.Typecheck.stdlib_source_files;
  (* The typecheck-side capability ceiling runs in every mode except a full
     compile: --check, --check-json, --emit-core-ast, the interpreter and
     --jit.  It is a cheap subset of the TIR-side ceiling, so its errors stop
     a program before anything is lowered; the TIR-side check
     ([Cap_static.check_program]) then runs only on a front-end-clean
     program, so nothing is reported twice.  On a full `--compile` it stays
     off: the compile path's own TIR ceiling is the check there, and the two
     would double-report.  Respects `--no-cap-strict`. *)
  March_typecheck.Typecheck.cap_strict_ceiling :=
    !cap_strict && not (!dump_tir || !emit_llvm || !do_compile || !dump_phases);
  set_library_lint (filename :: !check_json_files);
  March_typecheck.Typecheck.dump_role_authority := !dump_role_authority;
  (* This pipeline runs [Panic_surface_by_proof] below, so the typechecker's
     syntactic ban must leave the contracted names to it.  Set BEFORE
     [check_module_full] — the flag is read during that call.  [run_check_cmd]
     sets it too for `march check`, which runs the same passes; `march caps`
     and the LSP never run refinecheck, so they keep the old unconditional
     ban. *)
  March_typecheck.Typecheck.proof_based_panic_surface := true;
  (* Seed pass 1 from the cached stdlib typecheck env instead of
     re-typechecking [stdlib_decls] from scratch every run — stdlib
     typecheck alone is the dominant fixed cost of a `march file.march`
     interpreted start.  Checking [user_only_desugared] (no stdlib decls)
     against that seed is behaviorally identical to combined-checking
     [desugared] for the user's own portion — same [check_module_core] pass
     1/1b/2 machinery either way (see [get_stdlib_tc_env]'s docstring) — and
     the returned [type_map] is the seed's own hashtable with the user
     decls' entries added into it, so it still carries stdlib's span entries
     for the lowering pass below. [desugared] (stdlib-prepended) is
     untouched and still what gets lowered.

     ONLY when [no_shadowing]: see the comment on [no_shadowing] above for
     why a shadowed stdlib module set makes the seed itself unsound, not
     just cache-stale — mirrors [run_check_cmd]'s identical fallback. *)
  let (errors, type_map, typecheck_env) =
    if no_shadowing then
      let seed_env = get_stdlib_tc_env ~for_js:is_js_target stdlib_decls in
      March_typecheck.Typecheck.check_module_full ~seed_env user_only_desugared
    else
      March_typecheck.Typecheck.check_module_full desugared
  in
  March_driver.Stdlib_replace.report ~errors ~stdlib_decls
    ~user_decls:user_only_desugared.March_ast.Ast.mod_decls;
  (* Whether the program parses and typechecks — what --refine-infer needs.
     Taken BEFORE the refinement passes, whose own findings (an unproven
     obligation under `cap verified`, a violation) are exactly what inference
     is for and must not gate it. *)
  (* Gated on the errors `--check` rejects on: those in a user file.  A type
     error located in a stdlib file is never printed and never fails `--check`
     (a user record named like a stdlib one, e.g. `NodeInfo`, leaves one in
     cluster_node.march), so gating on it skipped inference on a program the
     user had nothing to fix in.  With --refine-infer-stdlib the stdlib is a
     target, so its errors gate too, and the skip line names them. *)
  if !dump_captures then
    print_string
      (March_typecheck.Capture.render ~file:filename
         (March_typecheck.Typecheck.capture_analyse typecheck_env desugared.March_ast.Ast.mod_decls));
  let infer_gate_errors =
    List.filter (fun (d : March_errors.Errors.diagnostic) ->
        d.severity = March_errors.Errors.Error
        && (!refine_infer_stdlib || !refine_infer_modules <> [] || user_diag ~filename ~user_files d))
      (March_errors.Errors.sorted errors) in
  let typed_ok = infer_gate_errors = [] in
  stamp "infer";
  (* Phase A1b: discharge refinement-precondition VCs at call sites. *)
  let audit_result = ref [] in
  let reflect_certs = ref None in
  run_refine_passes ~stdlib_decls ~pre_desugar_decls:module_ast.March_ast.Ast.mod_decls ~type_map
    ~filename ~user_files
    ?audit:(if !refine_audit then Some (fun r -> audit_result := r) else None)
    ?reflect_certs:(if (!reflect_report || !law_coverage) && not !termination_report then Some reflect_certs else None)
    ?skip_stdlib_bodies:(refine_skip_stdlib_bodies ~filename)
    ~after_refine:(fun () ->
      if !refine_report then print_refine_report ~filename ~user_files ();
      if !refine_report_sites && not !refine_report_sites_all then
        print_refine_report_sites ~filename ~user_files ();
      if !validate_projections then Session_validate.print module_ast.March_ast.Ast.mod_decls;
      if !guarantees then
        Guarantees.print ~filename ~user_files ~surface:module_ast.March_ast.Ast.mod_decls
          desugared.March_ast.Ast.mod_decls;
      if !termination_report then
        print_termination_report ~filename ~user_files ~type_map desugared;
      if !refine_audit then print_refine_audit ~filename ~user_files !audit_result;
      stamp "refine")
    ~after_safety:(fun () ->
      stamp "div-overflow";
      if !refine_report_sites_all then print_refine_report_sites_all ~filename ~user_files ();
      if !proof_trust_probe then
        Proof_diagnostics.print_trust_probe ~input:(Proof_diagnostics.input_id desugared) ~is_user_span:(fun span ->
          user_diag_file ~filename ~user_files span.March_ast.Ast.file);
      if !proof_diagnostics || !proof_diagnostics_json || !recheck_proof <> None then
        Proof_diagnostics.print ~filename ~is_user_span:(fun span ->
          user_diag_file ~filename ~user_files span.March_ast.Ast.file)
          ~input:(lazy (Proof_diagnostics.input_id desugared))
          ~options:(["--refine-rlimit"; string_of_int !March_refine.Solver.default_rlimit]
                    @ (if !measure_axioms then [] else ["--no-measure-axioms"])
                    @ (if !stdlib_source then ["--stdlib-source"] else [])
                    @ Option.fold ~none:[] ~some:(fun f -> ["--topology"; f]) !topology_file
                    @ Option.fold ~none:[] ~some:(fun f -> ["--dep-grants"; f]) !dep_grants_flag)
          ~json:!proof_diagnostics_json ~selector:!recheck_proof;
      if !reflect_deps then print_reflect_deps ~filename ~entry_mod:module_ast.March_ast.Ast.mod_name.March_ast.Ast.txt ~user_files ();
      if !emit_lemma_manifest then begin
        print_string
          "# The stdlib lemmas the refinement checker proved, with a digest of every file each one's\n\
           # theorem and proof reach (reflection design, phase 3).  A stdlib lemma whose line\n\
           # still matches is admitted without re-proving it.  Regenerate with\n\
           # scripts/gen-lemma-manifest.sh; a test fails when this file is stale.\n";
        List.iter (fun (q, d) -> Printf.printf "%s\t%s\n" q d)
          (List.sort_uniq compare !March_refinecheck.Refine_check.manifest_rows)
      end;
      if !reflect_parity then run_reflect_parity ~filename ~user_files ();
      if !lemma_test then run_lemma_test ~filename ~entry_mod:module_ast.March_ast.Ast.mod_name.March_ast.Ast.txt ();
      if !reflect_report then
        print_reflect_report ~filename ~user_files ~type_map ~certs:!reflect_certs
          ~recheck:(fun () ->
            March_refinecheck.Refine_check.check_module ~measure_axioms:!measure_axioms
              ~stdlib_files:(stdlib_span_files stdlib_decls)
              ~pre_desugar_decls:module_ast.March_ast.Ast.mod_decls ~type_map
              (March_errors.Errors.create ()) desugared)
          desugared;
      if !law_coverage then
        print_law_coverage ~filename ~user_files ~type_map ~certs:!reflect_certs
          ~file_mod:module_ast.March_ast.Ast.mod_name.March_ast.Ast.txt
          ~recheck:(fun () ->
            March_refinecheck.Refine_check.check_module ~measure_axioms:!measure_axioms
              ~stdlib_files:(stdlib_span_files stdlib_decls)
              ~pre_desugar_decls:module_ast.March_ast.Ast.mod_decls ~type_map
              (March_errors.Errors.create ()) desugared)
          desugared)
    ~after_panic:(fun () ->
      stamp "panic-surface";
      (* Precondition suggestion.  Must follow the report and the two passes
         above: every hypothesis probe resets the obligation ledger, so
         anything that reads it afterwards would describe the last hypothesis
         rather than the program. *)
      if !refine_suggest_target <> None || !refine_suggest_all then
        print_refine_suggestions ~filename ~user_files desugared;
      if !refine_suggest_post <> None || !refine_suggest_post_all then
        print_refine_postconditions ~filename ~user_files desugared;
      (* Never propose on a program that does not check: the tree may be half
         typed, and a proposal would describe a program that does not exist. *)
      if (!refine_infer || !refine_infer_json || !refine_infer_apply || !refine_infer_diff) then begin
        if not typed_ok then begin
          prerr_endline "--refine-infer: skipped, the program has errors (fix them first)";
          (* Name where, so a skip is never the only line: the first three. *)
          List.iteri (fun i (d : March_errors.Errors.diagnostic) ->
              if i < 3 then
                let msg = match String.index_opt d.message '\n' with
                  | Some j -> String.sub d.message 0 j | None -> d.message in
                Printf.eprintf "  %s:%d: %s\n" d.span.March_ast.Ast.file
                  d.span.March_ast.Ast.start_line msg)
            infer_gate_errors
        end
        else print_refine_infer ~filename ~user_files desugared
      end)
    errors desugared;
  stamp "typecheck";
  (* Capture inference (ocap phase 8a) runs only on demand: for
     --dump-captures above, for an editor hover, and for the soundness
     oracle.  MARCH_CAPTURES=1 forces it here and discards the result, to
     measure what turning it on for every build would cost
     (scripts/capture-cost.sh); MARCH_CAPTURES=all also analyses every
     stdlib function, reached or not. *)
  (match Sys.getenv_opt "MARCH_CAPTURES" with
   | Some ("1" | "all" as mode) ->
     let migrate = Sys.getenv_opt "MARCH_CAPTURE_MIGRATE" = Some "1" in
     let r =
       March_typecheck.Typecheck.capture_analyse ~all:(mode = "all") ~migrate typecheck_env
         desugared.March_ast.Ast.mod_decls
     in
     (* The migration's edits, one NDJSON diagnostic per line, for
        scripts/capture-migrate.sh to apply (ocap phase 8c-2). *)
     (if migrate then
        List.iter
          (fun (f : March_typecheck.Capture.sig_finding) ->
             match f.f_fix with
             | Some _ ->
               Printf.eprintf "[capture-fix] %s\n"
                 (March_errors.Errors.render_diagnostic_json
                    { March_errors.Errors.severity = March_errors.Errors.Warning; span = f.f_at; message = f.f_message;
                      labels = []; notes = []; code = f.f_code; fix = f.f_fix })
             | None -> ())
          r.March_typecheck.Capture.signature_findings);
     (* A scoped handle that leaves its callback inside the stdlib is not a
        diagnostic of this program (the escape check reports the program's
        own); the sweep test reads these lines. *)
     List.iter
       (fun (e : March_typecheck.Capture.escape) ->
          Printf.eprintf "[capture-escape] %s:%d: the `%s` handle\n" e.e_at.March_ast.Ast.file
            e.e_at.March_ast.Ast.start_line e.e_open)
       r.March_typecheck.Capture.escapes;
     (* Likewise a written signature that does not hold (ocap phase 8c). *)
     List.iter
       (fun (f : March_typecheck.Capture.sig_finding) ->
          Printf.eprintf "[capture-signature] %s:%d: %s %s\n" f.f_at.March_ast.Ast.file
            f.f_at.March_ast.Ast.start_line f.f_code f.f_message)
       r.March_typecheck.Capture.signature_findings;
     stamp "captures"
   | _ -> ());
  (* Lemma erasure (§4.5): after the refinement checker, before anything
     lowers, interprets or JIT-compiles the program. *)
  let user_only_desugared = erase_lemmas_in ~errors ~whole:desugared user_only_desugared in
  (* The shell's identity table hashes source regions that run from one
     declaration to the next, so it must see the declarations the node's
     build hashed (before erasure, see "The shell's identity table" above):
     erasure drops lemma declarations, which moves where the one before them
     (the stdlib's `impl Eq(List(a))`) ends. *)
  let shell_client_decls = desugared.March_ast.Ast.mod_decls in
  let desugared = erase_lemmas ~errors desugared in
  (* Allocation contracts (`cap no_alloc` modules and @[no_alloc] functions)
     are judged on lowered TIR.  --check lowers on demand for them (below);
     the interpreter and --jit never lower, so they give one
     [no_alloc_unchecked] hint and run.  [user_only_desugared]: only the
     user's own obligations count. *)
  let user_contract_decls =
    March_tir.Alloc_contract.collect user_only_desugared in
  let interpreting =
    not (!dump_tir || !emit_llvm || !do_compile || !dump_phases || !do_check
         || !check_json || !check_migration || !emit_core_ast_file <> None)
  in
  if interpreting then
    Option.iter (March_errors.Errors.report errors)
      (March_tir.Alloc_contract.interpreter_hint user_contract_decls);
  (* Print diagnostics sorted by position, filtering stdlib-internal errors.
     "User" means any file loaded as user code: the entry file AND modules
     resolved from the source dir / MARCH_LIB_PATH.  Filtering by entry
     filename alone silently compiled ill-typed imported modules. *)
  (* [dedupe_cap_hints]: trims/drops Cap_infer's call-site hint when Check 1b
     already reported the identical missing capability at the identical
     span — see its doc comment above. Applied here, once, so every
     downstream consumer of [diags] (human-readable printing below,
     --check-json, --emit-core-ast) sees the same de-duplicated set. *)
  let is_user_file = user_diag ~filename ~user_files in
  List.iter (March_errors.Errors.report errors) (List.rev desugar_errors.diagnostics);
  let diags =
    March_errors.Errors.suppress_cascades ~visible:is_user_file
      (dedupe_cap_hints (March_errors.Errors.sorted errors)) in
  (* The front-end half of --check's accept/reject condition (has_user_errors
     || has_resolve_errors || has_desugar_errors; a parse error never gets
     this far, [compile] exits at the parse step), hoisted
     here so --emit-core-ast can reuse it without running the human-readable
     diagnostic-printing loop below (mirrors --check-json's short-circuit,
     which also runs before that loop).  It is NOT the whole condition:
     --check also rejects on the post-typecheck contract stage
     ([contract_diags] below), which --emit-core-ast folds in as well. *)
  let has_user_errors = List.exists (fun (d : March_errors.Errors.diagnostic) ->
      d.severity = March_errors.Errors.Error && is_user_file d
    ) diags in
  (* Input to the TIR-side capability checks (lib/driver/cap_static.ml),
     shared by every mode. *)
  let cap_static_input = {
    March_driver.Cap_static.desugared; stdlib_decls; tc_env = typecheck_env;
    type_map; src; filename; read_file; cap_strict = !cap_strict } in
  let print_cap_findings = print_cap_findings ~src ~filename ~read_file in
  (* Lazy lowering of stdlib fn bodies (Lower.lower_module ~lazy_bodies):
     only where the pre-mono prune runs and nothing between lowering and
     the prune reads functions the program does not reach.  Off, so eager
     as before: wherever the prune is off; the dumps and query/verify
     modes, which show every lowered function; a shared object, wasm and
     test builds; --report-contracts; the TRMC report and alias audit, which
     read every body; and three ocap features whose passes analyse whole
     modules before the prune (dependency grants, host-scoped network
     capabilities, test-build mocking).  The emitted program is the same
     either way (scripts/lazy-lower-gate.sh).

     Read by two lowerings: the compile path's, and the check paths' one
     shared lowering ([shared_check] below: the capability ceiling, which
     every --check runs since cap_strict is the default, and the allocation
     contracts).  Both run [Contract_pipeline.run], whose pre-mono prune has
     the same gate (opt, no hot reload, native, dce-pre-mono on), so what
     the check passes read, the pre-opt snapshot, is taken after the prune
     has removed every unreached stub.  The one reader before the prune,
     [Cap_static.host_scope_findings], runs only with host-scoped network
     capabilities, which keep lowering eager here. *)
  let can_prune_before_mono = lazy (
      let t = parse_target !target_str in
      let net_scoped () =
        not (List.for_all (fun (_, ds) -> ds = [])
               (March_typecheck.Typecheck.declared_net_scopes typecheck_env
                  ~entry_module:desugared.March_ast.Ast.mod_name.March_ast.Ast.txt)) in
      !opt_enabled && !hot_reload_prefix = None && not is_js_target
         && not (March_tir.Llvm_emit.is_wasm_target t) && t <> March_tir.Llvm_emit.Js
         && not !compile_so && not !do_test && not !report_contracts
         && March_tir.Pass_switch.on "dce-pre-mono"
         && not !dump_phases && Sys.getenv_opt "MARCH_DUMP_TXT" = None
         && !query_collector = None && !query_req = None
         && not (March_tir.Tir_verify.enabled ())
         && Sys.getenv_opt "MARCH_TRMC_REPORT" = None
         && Sys.getenv_opt "MARCH_ALIAS_AUDIT" = None
         && not (cap_mocking ())
         && March_caps.Dep_grants.active () = []
         && March_caps.Dep_grants.edges () = []
         && not (net_scoped ())) in
  let lazy_bodies = lazy (
    if March_tir.Pass_switch.on "lazy-lower" && Lazy.force can_prune_before_mono then
      Some { March_tir.Lower.lz_extra_roots = (fun () ->
          March_tir.Auth_rt.minted_callees ~needs:March_tir.Lower.fn_needs_tbl
            ~sites:March_tir.Lower.restrict_sites ~grants:March_tir.Lower.fn_grant_tbl) }
    else None) in
  (* The TIR-side capability checks for the modes that do not lower the
     program themselves (--check, --check-json, --emit-core-ast, the
     interpreter, --jit): lowered on demand by [Cap_static.check_program].
     Forced only on a front-end-clean program.  A program the compiler cannot
     lower is not rejected for it: one [cap_unchecked] warning says why. *)
  (* One lowering and pipeline run for both TIR-side passes below (the
     capability checks and the allocation contracts), when they would lower
     the same way: native, not --test.  It runs past the pre-opt snapshot
     only when the contract pass will read the result (it lowers at all, and
     this mode forces it: --check-json does not). *)
  let shared_check = lazy (
    if is_js_target || !do_test then None
    else
      let contracts_needed = March_tir.Contract_pipeline.check_contracts_needed
          ~user_decls:user_contract_decls
          ~user_ast:user_only_desugared.March_ast.Ast.mod_decls desugared in
      (* For capability-only file checks, use the ceiling's fallback roots
         before it gets the snapshot. Compute them only if DCE finds no
         ordinary entry point. The eager lowering oracle uses the same roots. *)
      let library_root =
        if (!do_check || !check_json) && not contracts_needed
           && Lazy.force can_prune_before_mono then
          let predicate = lazy (
            let user_fns = user_fn_names_of ~stdlib_files:(stdlib_span_files stdlib_decls)
                desugared in
            let stdlib_mods = stdlib_module_names stdlib_decls in
            is_user_tir_fn ~user_fns ~stdlib_mods) in
          Some (fun n -> Lazy.force predicate n)
        else None in
      March_tir.Contract_pipeline.shared_check ~type_map ~opt:!opt_enabled
        ?lazy_bodies:(Lazy.force lazy_bodies) ?library_root
        (* --timings: the check paths' lowering and pipeline used to be
           invisible after the `typecheck` stamp, though they are a third of
           a plain --check.  The counts also show whether lazy lowering
           engaged (scripts/lazy-lower-gate.sh --check reads them). *)
        ~stamp_tir:(fun label tir ->
            stamp (if not !do_timings then label
                   else
                     label ^ "  " ^ March_tir.Tir_metrics.to_string
                       (March_tir.Tir_metrics.of_module tir)
                     (* The snapshot the capability ceiling reads, as a
                        digest of its printed functions (in order) and
                        types: the gate's evidence that lazy lowering left
                        it unchanged, finer than the counts. *)
                     ^ (if label <> "check-pre-opt" then ""
                        else
                          "  tir=" ^ String.sub (Digest.to_hex (Digest.string
                            (String.concat "\n"
                               (List.map March_tir.Pp.string_of_fn_def tir.March_tir.Tir.tm_fns
                                @ List.map March_tir.Pp.string_of_type_def tir.March_tir.Tir.tm_types)))) 0 12)))
        ~full:(not !check_json && contracts_needed)
        desugared) in
  let cap_findings = lazy (
    cap_findings_of cap_static_input
      (March_driver.Cap_static.check_program ~test_mode:!do_test
         ?shared:(Lazy.force shared_check) ~opt:!opt_enabled
         ~is_js:is_js_target cap_static_input)) in
  let cap_diags () =
    List.filter_map (function
        | March_driver.Cap_static.Diag d -> Some d
        | March_driver.Cap_static.Bare _ -> None) (Lazy.force cap_findings) in
  let cap_rejected () = cap_findings_rejected (Lazy.force cap_findings) in
  let frontend_rejected =
    has_user_errors || has_resolve_errors
    || has_desugar_errors
  in
  (* Allocation contracts (`cap no_alloc`, @[no_alloc]) and the
     stdlib-mediated capability ceilings are judged on lowered TIR, so their
     diagnostics do not exist until this stage.  Shared by --check and
     --emit-core-ast so both give the same accept/reject answer (the answer
     `forge build` gives).  [check_contracts] lowers only when the program
     carries an obligation; on an ordinary program it is a list scan.  A
     lowering failure downgrades to a [no_alloc_unchecked] warning per
     obligation.  Forced only on a front-end-clean program, as --check only
     reaches it then. *)
  let contract_diags = lazy (
    List.filter is_user_file
      (March_tir.Contract_pipeline.check_contracts ~type_map
         ?shared:(Lazy.force shared_check) ~opt:!opt_enabled
         ~user_decls:user_contract_decls
         ~user_ast:user_only_desugared.March_ast.Ast.mod_decls desugared)) in
  let contract_rejected () =
    List.exists (fun (d : March_errors.Errors.diagnostic) ->
        d.severity = March_errors.Errors.Error) (Lazy.force contract_diags)
  in
  if !check_json then begin
    (* The TIR-side capability checks and the allocation contracts too, on
       a front-end-clean program, so `forge fix` and the editor see what
       --check rejects.  The contracts used to be left out: this exit came
       before [contract_diags] was ever forced.  A capability finding with
       no span has no JSON form: it goes to stderr as --check prints it. *)
    let cap =
      if has_user_errors || has_resolve_errors || has_desugar_errors then []
      else begin
        List.iter (function
            | March_driver.Cap_static.Bare text -> prerr_string text
            | March_driver.Cap_static.Diag _ -> ()) (Lazy.force cap_findings);
        cap_diags ()
      end in
    (* The resolver's errors (an unresolved import, a dependency-grants
       module conflict) were printed to stderr above; tooling sees them too. *)
    let resolve_diags =
      !resolve_warnings
      @ List.map March_resolver.Resolver.diagnostic_of_error resolve_errors in
    let contract = if frontend_rejected then [] else Lazy.force contract_diags in
    let all = resolve_diags @ diags @ contract @ cap in
    let shown = match !check_json_files with
      | [] -> Fix_verify.verify ~file:filename ~src ~verifiable:is_user_file all
      | files -> Fix_verify.verify_files ~entry:filename ~files ~verifiable:is_user_file all in
    List.iter (fun (d : March_errors.Errors.diagnostic) ->
      if is_user_file d then
        print_string (March_errors.Errors.render_diagnostic_json d ^ "\n")
    ) shown;
    (* A listed file this program did not load (not under the entry's
       directory or MARCH_LIB_PATH) gets the single-file run it would have
       had on its own. *)
    (match !check_json_files with
     | [] -> ()
     | files ->
       let loaded = List.map Fix_verify.realpath (filename :: user_files) in
       List.iter (fun f ->
           if not (List.mem (Fix_verify.realpath f) loaded) then
             List.iter (fun l -> print_string (l ^ "\n"))
               (Fix_verify.single_file_lines ~files f))
         files);
    exit 0
  end;
  (* --topology, after typechecking: each pool's derived caps and initiated
     roles (D22), and a written `caps` enforced against what the pool's hook
     and roles reach. Skipped when the program did not typecheck: the rows
     would describe a partial program. *)
  let topology_json =
    match topology_session with
    | Some (path, sess) when not frontend_rejected ->
      let derived = Topology_gen.derive sess typecheck_env in
      (match Topology_gen.reach_errors sess derived with
       | [] -> ()
       | errs ->
         List.iter (fun e -> Printf.eprintf "%s: error: topology: %s\n" path e) errs;
         exit 1);
      Some (Topology_gen.json sess derived)
    | _ -> None
  in
  if !emit_core_ast_file <> None then begin
    let contract = if frontend_rejected then [] else Lazy.force contract_diags in
    let cap = if frontend_rejected then [] else cap_diags () in
    Emit_core_ast.run ~topology:topology_json ~filename ~user_files ~user_ast ~type_map
      ~diags:(diags @ contract @ cap) ~is_user_file ~typecheck_env
      ~rejected:(frontend_rejected || contract_rejected ()
                 || ((not frontend_rejected) && cap_rejected ()))
  end;
  (* Under --shell, only errors: they stop the session.  The program's
     warnings and refinement hints are the build's business, and a real
     project (forgepm) printed screens of them before the first prompt. *)
  (* Under --check each fix is shown with the tier it earned on a re-check,
     as --check-json prints it.  A build or run shows the tier the compiler
     declared: re-checking there would rerun a compile. *)
  let shown =
    if !do_check && !shell_socket = None
    then Fix_verify.verify ~file:filename ~src ~verifiable:is_user_file diags else diags in
  List.iter (fun (d : March_errors.Errors.diagnostic) ->
      if is_user_file d
         && (!shell_socket = None || d.severity = March_errors.Errors.Error) then
        emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d))
    ) shown;
  (* --shell: the program typechecked as the node's build did; hand it to the
     remote shell instead of running or compiling it (bin/shell_cmd.ml). *)
  (match !shell_socket with
   | Some socket ->
     if frontend_rejected then exit 1;
     Shell_cmd.run ~socket ~program:desugared ~ident_decls:shell_client_decls ~type_map ~tc_env:typecheck_env
       ~timeout_ms:!shell_timeout_ms ~force:!shell_force ~inputs:!shell_inputs
   | None -> ());
  (if !hot_reload_prefix <> None && not frontend_rejected then begin
     let ds = List.filter is_user_file (hcr_invariant_diags desugared.March_ast.Ast.mod_decls) in
     List.iter (fun d ->
         emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d))) ds;
     if List.exists (fun (d : March_errors.Errors.diagnostic) ->
         d.severity = March_errors.Errors.Error) ds then exit 1
   end);
  let compile_mode = !dump_tir || !emit_llvm || !do_compile || !dump_phases in
  (if !do_compile && !cap_sandbox && !hot_reload_prefix <> None && not frontend_rejected then begin
    let caps = own_caps_of_this_module ~stdlib_files:(stdlib_span_files stdlib_decls)
        typecheck_env desugared in
    if not (List.exists (fun c ->
        March_caps.Cap_lattice.cap_subsumes "IO.FileWrite" c ||
        March_caps.Cap_lattice.cap_subsumes c "IO.FileWrite") caps) then
      emit_diag_text "Warning: --hot-reload --cap-sandbox without IO.FileWrite: CAS upload, activation state, and audit writes require an IO.FileWrite grant; read-only reload queries remain available.\n"
  end);
  (* --jit: replace the tree-walking interpreter with the in-process ORC JIT
     for this run.  Every diagnostic above has already been produced and
     printed exactly as in interpreted mode — this flag only swaps the
     execution engine underneath, never the checking.

     Actor programs fall back to the interpreter with a notice, mirroring the
     REPL's own [actors_declared] guard: actor lowering emits dispatch tables
     the incremental fragment path does not yet set up.  The check walks
     nested modules too, and looks at [user_only_desugared] so a stdlib actor
     could never trigger it.  Suppressed on an error/compile/check run so the
     notice can't appear on a program that is about to exit 1 anyway. *)
  let jit_run =
    !jit_mode
    && not compile_mode && not !do_check && not !check_migration
    && not frontend_rejected
    (* The time-travel debugger (--debug / --debug-tui) only exists in the
       tree-walking interpreter: [March_debug.Debug.install] hooks the eval
       loop below, and the JIT has no equivalent hook.  Route back to the
       interpreter with a notice, same pattern as the shadowing/actor arms
       below, rather than silently dropping the user's explicit --debug
       request.  Checked first so it takes precedence over those arms. *)
    && (if not (!debug_mode || !debug_tui_mode) then true
        else begin
          Printf.eprintf
            "march: --jit does not support the debugger; running interpreted\n%!";
          false
        end)
    (* A program that shadows a stdlib module must NOT be JIT'd.  The --jit arm
       feeds [get_stdlib_tc_env]'s seed env into [run_program]'s typecheck, and
       [no_shadowing] is exactly the condition under which that seed env is
       sound (see its definition above: when a user module shadows a stdlib
       one, the seed is unsound whether cached or not, which is why the
       typecheck above falls back to a from-scratch combined check).  Here the
       consequence would be worse than wrong diagnostics: run_program's
       type_map feeds LOWERING. *)
    && (if no_shadowing then true
        else begin
          Printf.eprintf
            "march: --jit does not support stdlib-shadowing programs yet; running interpreted\n%!";
          false
        end)
    && (let rec has_actor (ds : March_ast.Ast.decl list) =
          List.exists (function
            | March_ast.Ast.DActor _ -> true
            | March_ast.Ast.DMod (_, _, inner, _) -> has_actor inner
            | _ -> false) ds
        in
        if has_actor user_only_desugared.March_ast.Ast.mod_decls then begin
          Printf.eprintf
            "march: --jit does not support actor programs yet; running interpreted\n%!";
          false
        end else true)
  in
  (* In compile mode, abort on user-file errors only.  Stdlib errors
     (e.g. http_client) are tolerated since those modules are WIP. *)
  (* The interpreter and --jit: the TIR-side capability checks run before
     the program does (ocap phase 3). *)
  if interpreting && not frontend_rejected && not !check_migration then
    run_interp_cap_checks ~input:cap_static_input ~test_mode:!do_test
      ~is_js:is_js_target;
  if not frontend_rejected then emit_protocols ();
  if frontend_rejected then exit 1
  (* --check: stop after typecheck.  Diagnostics above already printed; we just
     exit 0 so tooling (forge build / forge check) can treat a clean typecheck
     as a pass.  Warnings do not fail the exit code — consistent with eval and
     compile modes. *)
  else if !do_check then begin
    (* Allocation contracts / capability ceilings: see [contract_diags]. *)
    let contract_diags = Lazy.force contract_diags in
    List.iter (fun (d : March_errors.Errors.diagnostic) ->
        Printf.eprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d)
      ) contract_diags;
    if contract_rejected () then exit 1;
    (* The capability ceiling and host scopes, on lowered TIR. *)
    print_cap_findings (Lazy.force cap_findings);
    if cap_rejected () then exit 1;
    (* Cache successful check result so the next identical-source invocation
       exits immediately without re-running the typecheck pipeline (the early
       CAS hit at the top of this function does `exit 0` printing nothing).

       DETERMINISM: only cache when this run printed NO user-facing diagnostics.
       A cache hit short-circuits BEFORE the diagnostic-printing pass, so if we
       cached a run that emitted warnings/hints, the next identical --check would
       exit silently and those diagnostics would vanish — making --check output
       nondeterministic (shown on the caching run, absent on cached runs, and
       reappearing whenever the shared project-root CAS store is cleared). By
       caching only diagnostic-free runs, a hit provably corresponds to "clean,
       nothing to print", so the silent exit is byte-identical to a fresh run.
       Files that do emit warnings/hints are simply re-checked each time and
       print the same diagnostics every run. This does not change WHICH
       diagnostics are emitted — only whether the cache may suppress them. *)
    let printed_user_diag =
      List.exists is_user_file diags || contract_diags <> []
      || Lazy.force cap_findings <> []
    in
    (match source_cas_state with
     | Some (src_store, src_ch) when not printed_user_diag ->
       March_cas.Cas.store_artifact src_store src_ch filename;
       Option.iter (fun f -> f ~user_files ~artifact:filename ~diag:"") !depend_store
     | Some _ | None -> ());
    exit 0
  end
  else if !check_migration then Schema_migration.run ~src ~desugared
  else if compile_mode then begin
   try
    (* -dump-phases: collect per-stage JSON graphs *)
    let phases = ref [] in
    (* MARCH_DUMP_TXT=<substring> prints the pretty-printed TIR at every
       snap_tir checkpoint whose label contains the substring (`all` matches
       every stage).  --dump-tir only shows the very end of the pipeline, which
       is too late to tell whether a pass CREATED a construct or merely
       preserved one; this makes the intermediate stages readable without
       going through the --dump-phases JSON. *)
    let dump_txt = Sys.getenv_opt "MARCH_DUMP_TXT" in
    let snap_tir label tir =
      Option.iter (fun c -> March_query.Query.Collector.observe c label tir) !query_collector;
      if !dump_phases then
        phases := March_dump.Dump.tir_phase tir label :: !phases;
      match dump_txt with
      | Some pat when pat = "all" || contains_substring label pat ->
        Printf.eprintf "===== %s =====\n" label;
        List.iter (fun fn ->
          Printf.eprintf "%s\n\n" (March_tir.Pp.string_of_fn_def fn))
          tir.March_tir.Tir.tm_fns;
        (* Flush now: the C compiler and linker write their own warnings
           straight to fd 2 later in the build, and an unflushed dump was
           cut in two by them wherever the channel buffer happened to end
           (test_dep_grants `frames` greps this dump for one call). *)
        flush stderr
      | _ -> ()
    in
    (* Phase 1: AST after parse+desugar — user file only (no stdlib). *)
    (if !dump_phases then
       phases := March_dump.Dump.ast_phase user_ast "parse" :: !phases);
    let lazy_bodies = Lazy.force lazy_bodies in
    let launch =
      (* The freestanding browser has no process environment supplying
         MARCH_GRANT. Authority.launch_init is a no-op for unscoped requests
         when that grant is empty. *)
      parse_target !target_str <> March_tir.Llvm_emit.Wasm32Unknown
      || !do_test || snd (March_typecheck.Typecheck.launch_request desugared)
    in
    March_tir.Lower_state.html_render_native :=
      (match parse_target !target_str with
       | March_tir.Llvm_emit.Js -> false
       | t -> not (March_tir.Llvm_emit.is_wasm_target t));
    let tir =
      try March_tir.Lower.lower_module ~type_map ~test_mode:!do_test ~hot_reload:(Option.is_some !hot_reload_prefix) ~launch ?lazy_bodies desugared
      with
      | March_errors.Errors.Diagnostic_exn d ->
        (* A positioned rejection of something the compiled backend does not
           support (e.g. the interpreter-only supervisor DSL): rendered like
           every other diagnostic, rc=1. *)
        emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d));
        exit 1
      | Failure msg ->
        (* An internal invariant violation: one clean line and rc=1, not
           `Fatal error: exception Failure` plus a backtrace and rc=2. *)
        Printf.eprintf "march: internal error while lowering to TIR: %s\n%!" msg;
        exit 1
    in
    (* Host scopes on IO.NetConnect (lib/tir/net_scope.ml;
       specs/2026-11-09-host-scoped-network-capabilities-design.md).  Here,
       straight after lowering, because function names are still source names
       and a call's arguments are still the literals the program wrote.  The
       check refuses a host-scoped module's network use whose destination it
       cannot prove inside the scope; the rewrite then points that module's
       redirect-capable HttpClient calls at their scope-checking twins. *)
    let tir =
      let scopes =
        March_typecheck.Typecheck.declared_net_scopes typecheck_env
          ~entry_module:tir.March_tir.Tir.tm_name
      in
      if List.for_all (fun (_, ds) -> ds = []) scopes then tir
      else begin
        let r = March_driver.Cap_static.host_scope_findings cap_static_input tir in
        if r.March_driver.Cap_static.count > 0 then begin
          print_cap_findings r.March_driver.Cap_static.findings;
          Printf.eprintf "%d host-scope violation(s).\n%!" r.March_driver.Cap_static.count;
          exit 1
        end;
        March_tir.Net_scope.rewrite ~scopes tir
      end
    in
    (* Ocap phase 7: in a test build every interceptable capability operation
       goes through its dispatch wrapper, which consults the `mock` layers of
       the current authority ([Mock_dispatch]).  Right after lowering, where a
       builtin call is still an EApp of its source name. *)
    let tir = if cap_mocking () then March_tir.Mock_dispatch.rewrite tir else tir in
    (* @[vectorize]/@[vectorize(warn)]: this is the one point in the
       pipeline where a TIR fn's name is still exactly its source name —
       Mono hasn't mangled/duplicated anything yet, Defun hasn't lifted
       any lambdas yet — so AST attrs can be matched to TIR functions by
       plain name equality. Installs a sentinel call (see
       Vectorize_mark's doc comment) that survives everything between
       here and Vectorize_check.check far below, including inlining.
       Native/wasm compile only — no sentinel should reach Js_emit.ml, which
       has no codegen arm for the synthetic call this pass introduces. *)
    let tir = if is_js_target then tir else March_tir.Vectorize_mark.mark desugared tir in
    (* Inject IO-module names from the typecheck env so the policy audit can
       identify calls that require Cap(IO) at the TIR level. *)
    let io_modules =
      List.filter_map (fun (mod_name, caps) ->
        if List.exists (fun c ->
          c = "IO" ||
          (String.length c > 3 && String.sub c 0 3 = "IO.")
        ) caps
        then Some mod_name
        else None
      ) typecheck_env.March_typecheck.Typecheck.module_caps
    in
    let tir = { tir with March_tir.Tir.tm_io_fns = io_modules } in
    (* Ocap phase 4: run-time frames for function `needs` clauses that carry
       a scope or reach an actor spawn (lib/tir/auth_rt.ml).  First, phase 5:
       a `restrict` block keeps its frame only where the static proof is not
       enough ([Auth_rt.restricts]).  After the
       passes above, which key on a fn's source name and body, and before
       Mono.  A program with no such clause comes back physically unchanged.
       Then function values capture the authority they are made under
       (Task 5); with no frame that is the identity too. *)
    let tir, restricts_kept =
      March_tir.Auth_rt.restricts tir ~sites:March_tir.Lower.restrict_sites in
    let tir, frames_kept =
      March_tir.Auth_rt.frames tir ~needs:March_tir.Lower.fn_needs_tbl in
    (* Ocap phase 6: a granted dependency package's fns run under its grant
       ([Auth_rt.grants]); with no grants file the table is empty and this is
       the identity. *)
    let tir, grants_kept =
      March_tir.Auth_rt.grants tir ~tbl:March_tir.Lower.fn_grant_tbl in
    (* Nested grants: a call written in a dependency of another dependency's
       fn runs under the first one's grant for it; identity without them. *)
    let tir, edges_kept = March_tir.Auth_rt.edges tir in
    (* A mock (ocap phase 7) is a layer too: closures made inside one keep it. *)
    let has_frames = frames_kept || restricts_kept || grants_kept || edges_kept
                     || !March_tir.Lower.mock_sites > 0 in
    let tir = March_tir.Auth_rt.captures tir ~has_frames ~repl:false in
    (* Ocap phase 4, Task 4b: a native binary judges capability operations
       with the C runtime's copy of the Authority policy
       (runtime/march_authority.c), so it links no March matcher or parser
       (lib/tir/auth_native.ml).  JS and wasm keep the March policy. *)
    let tir =
      let t = parse_target !target_str in
      if t = March_tir.Llvm_emit.Js || March_tir.Llvm_emit.is_wasm_target t then tir
      else March_tir.Auth_native.retarget tir in
    snap_tir "tir-lower" tir;
    (* A6: the same per-pass counts Contract_pipeline puts on its stamps. *)
    stamp (if !do_timings
           then "lower  " ^ March_tir.Tir_metrics.to_string
                  (March_tir.Tir_metrics.of_module tir)
           else "lower");
    (* Phase 5: collect actor state schemas for .schemas.json emission.
       Picks up TDRecord entries named *_State — the state record emitted
       by lower_actor for every actor definition. Only collected when both
       --hot-reload and --compile-so are active. *)
    let rec ty_to_schema_str = function
      | March_tir.Tir.TInt    -> "Int"
      | March_tir.Tir.TBool   -> "Bool"
      | March_tir.Tir.TFloat  -> "Float"
      | March_tir.Tir.TString -> "String"
      | March_tir.Tir.TUnit   -> "Unit"
      | March_tir.Tir.TCon (n, []) -> n
      | March_tir.Tir.TCon (n, args) ->
        n ^ "(" ^ String.concat "," (List.map ty_to_schema_str args) ^ ")"
      | March_tir.Tir.TTuple ts ->
        "(" ^ String.concat "," (List.map ty_to_schema_str ts) ^ ")"
      | other -> March_tir.Tir.show_ty other
    in
    (* Build actor_name → @compat policy map from the desugared AST.
       Walks all module-level and nested DActor declarations. *)
    let rec collect_actor_compat acc (decls : March_ast.Ast.decl list) =
      List.fold_left (fun acc d ->
          match d with
          | March_ast.Ast.DActor (_, name, adef, _) ->
            (name.March_ast.Ast.txt, adef.March_ast.Ast.actor_compat) :: acc
          | March_ast.Ast.DMod (_, _, inner, _) ->
            collect_actor_compat acc inner
          | _ -> acc
        ) acc decls
    in
    let actor_compat_map : (string * string) list =
      collect_actor_compat [] desugared.March_ast.Ast.mod_decls in
    let rec collect_actor_invariant acc (decls : March_ast.Ast.decl list) =
      List.fold_left (fun acc d ->
          match d with
          | March_ast.Ast.DActor (_, name, adef, _) ->
            (match adef.March_ast.Ast.actor_invariant with
             | None -> acc
             | Some e -> (name.March_ast.Ast.txt, e) :: acc)
          | March_ast.Ast.DMod (_, _, inner, _) ->
            collect_actor_invariant acc inner
          | _ -> acc
        ) acc decls
    in
    let actor_invariant_map : (string * March_ast.Ast.expr) list =
      collect_actor_invariant [] desugared.March_ast.Ast.mod_decls in
    (* Each actor's declaration, so the schema writer can record the
       refinements the TIR types below have already erased (a state field's
       `{Int | _ >= 0}`, a handler parameter's).  forge's deploy gate proves
       the running version's contracts imply the new one's
       (specs/todos/2026-11-04-hcr-refinement-strengthening-unchecked.md);
       without them a deploy that only strengthens a refinement looks like
       no change at all.  Keyed by module path joined with "__" (the TIR
       state record's prefix) ahead of the bare name, as the lookups below
       try the full key first. *)
    let actor_defs : (string * March_ast.Ast.actor_def) list =
      let rec walk path acc (decls : March_ast.Ast.decl list) =
        List.fold_left (fun acc d ->
            match d with
            | March_ast.Ast.DActor (_, name, adef, _) ->
              let bare = name.March_ast.Ast.txt in
              let full = if path = "" then bare else path ^ "__" ^ bare in
              (full, adef) :: acc
            | March_ast.Ast.DMod (m, _, inner, _) ->
              let p = if path = "" then m.March_ast.Ast.txt
                else path ^ "__" ^ m.March_ast.Ast.txt in
              walk p acc inner
            | _ -> acc
          ) acc decls
      in
      let full = List.rev (walk "" [] desugared.March_ast.Ast.mod_decls) in
      let bare = List.map (fun (k, a) ->
          let b = match String.rindex_opt k '_' with
            | Some i when i > 0 && k.[i - 1] = '_' ->
              String.sub k (i + 1) (String.length k - i - 1)
            | _ -> k in
          (b, a)) full in
      full @ bare
    in
    let actor_schemas : (string * (string * March_tir.Tir.ty) list) list =
      if Option.is_some !hot_reload_prefix then
        List.filter_map (fun td ->
            match td with
            | March_tir.Tir.TDRecord (tname, fields)
              when let n = String.length tname in
                   n > 6 && String.sub tname (n - 6) 6 = "_State" ->
                let actor_name = String.sub tname 0 (String.length tname - 6) in
                let user_fields = List.filter (fun (nm, _) ->
                    nm = "" || nm.[0] <> '$') fields in
                Some (actor_name, user_fields)
            | _ -> None
          ) tir.March_tir.Tir.tm_types
        |> List.sort (fun (a, _) (b, _) -> String.compare a b)
      else []
    in
    (* DD step 6 (plan II.4.8): each actor's handler signatures (its lowered
       `<Actor>_Msg` variant), and, for an actor with an `<actor>_migrate_msg`,
       the constructors of that function's OLD message type.  forge diffs the
       first against the running version's (a removed handler or a changed
       parameter type is a message-type change) and pins the second to it. *)
    let variant_ctors (tname : string) =
      let all = List.filter_map (function
          | March_tir.Tir.TDVariant (n, ctors) -> Some (n, ctors)
          | _ -> None) tir.March_tir.Tir.tm_types in
      match List.assoc_opt tname all with
      | Some c -> Some c
      | None ->
        (* Types are canonicalized to their bare name (`V1.Msg` -> `Msg`)
           while the declaration keeps its module path: match the suffix,
           and only when it is unambiguous. *)
        let sfx = "." ^ tname in
        let sl = String.length sfx in
        (match List.filter (fun (n, _) ->
             let nl = String.length n in
             nl > sl && String.sub n (nl - sl) sl = sfx) all with
         | [ (_, c) ] -> Some c
         | _ -> None) in
    let actor_handlers : (string * (string * March_tir.Tir.ty list) list) list =
      List.filter_map (fun (actor, _) ->
          Option.map (fun c -> (actor, c)) (variant_ctors (actor ^ "_Msg")))
        actor_schemas in
    let actor_migrate_msg_from : (string * (string * March_tir.Tir.ty list) list) list =
      List.filter_map (fun (fn : March_tir.Tir.fn_def) ->
          let name = fn.March_tir.Tir.fn_name in
          let sfx = March_tir.Tir_names.migrate_msg_suffix in
          let nl = String.length name and sl = String.length sfx in
          if nl <= sl || String.sub name (nl - sl) sl <> sfx then None
          else
            let before = String.sub name 0 (nl - sl) in
            let last = match String.rindex_opt before '.' with
              | None -> before
              | Some i -> String.sub before (i + 1) (String.length before - i - 1) in
            let actor = String.capitalize_ascii last in
            (* Lowering bound the old type to its declaration
               (Migrate_msg_pins); the parameter's own type is the bare
               canonical name, ambiguous once two actors migrate. *)
            match March_tir.Migrate_msg_pins.old_type_of_fn name with
            | Some decl -> Option.map (fun c -> (actor, c)) (variant_ctors decl)
            | None ->
            match fn.March_tir.Tir.fn_params with
            | [ p ] ->
              (match p.March_tir.Tir.v_ty with
               | March_tir.Tir.TCon (tn, _) ->
                 Option.map (fun c -> (actor, c)) (variant_ctors tn)
               | _ -> None)
            | _ -> None)
        tir.March_tir.Tir.tm_fns in
    (* Capture the interface-dispatch table before it is cleared by lower_module.
       Passed to monomorphize so it can resolve interface calls in functions
       that were polymorphic during lowering but now have concrete types. *)
    let iface_methods = March_tir.Lower.get_iface_methods () in
    (* Everything from TRMC through Native_map_inline now lives in
       [March_tir.Contract_pipeline.run], shared with the LSP so both see the
       same TIR.  The driver-only concerns that used to be interleaved with the
       passes are hooks: the policy audit after Fusion, and capability
       attribution / --cap-strict just before Opt.run (both may [exit 1]). *)
    let policy_audit tir =
      (* Phase 3b: policy-tag audit — report violations in Tagged(_, P) functions. *)
      let policy_violations = March_tir.Policy_dce.audit tir in
      List.iter (fun (_fn_name, msg) ->
        Printf.eprintf "Error: %s\n\n" msg
      ) policy_violations;
      if policy_violations <> [] then exit 1
    in
    let cap_state = ref None in
    let before_opt (pre_opt_tir : March_tir.Tir.tir_module) =
    (* Per-module capability attribution MUST be taken here, before the
       inliner runs: it folds a dependency's small function into its caller
       and the module boundary is gone by emission time, so attributing then
       would credit the dependency's IO to the application.  Pruned first so
       a dependency feature nothing calls contributes no owner row — that is
       what makes "use one function of a library" cost only that function's
       capabilities.  Both passes are pure, so this observes the pipeline
       without perturbing it. *)
    let cap_attrib =
      March_driver.Cap_static.cap_attribution cap_static_input ~pre_opt:pre_opt_tir
    in
    (* --cap-strict: `needs` as a hard ceiling.  Deliberately checked here,
       against attributed use, rather than by a fifth source-level AST walk.
       The four existing walks in Typecheck do NOT cover the same routes —
       measured, a stdlib-mediated `File.write` produced no diagnostic at all,
       because Check 4 walks `DUse` declarations and stdlib modules are
       ambiently available without one.  Emitted code collapses all routes
       into one rule and cannot be evaded by re-routing through a helper.

       Runs BEFORE the CAS artifact lookup below, so a warm cache cannot
       skip it; "capstrict" is also in cas_flags so a strict build never
       reuses an artifact produced without the check. *)
    (* Per-module declared needs, in the same (cap, owner) shape as
       attribution.  Used both by --cap-strict below and, emitted into the
       artifact, by `forge cap inspect --strict` on a binary it did not
       build.  The entry module is unwrapped by desugar (~is_entry:true) so
       it has no DMod and never lands in [module_caps]; its needs accumulate
       in [mod_needs].  Attribution names it by [tm_name], so bind the two
       together or every entry-module capability reads as undeclared. *)
    let cap_module_caps =
      (pre_opt_tir.March_tir.Tir.tm_name,
       typecheck_env.March_typecheck.Typecheck.mod_needs)
      :: typecheck_env.March_typecheck.Typecheck.module_caps
    in
    let cap_decls =
      List.concat_map
        (fun (m, needs) -> List.map (fun c -> (c, m)) needs)
        cap_module_caps
      |> List.sort_uniq compare
    in
    (* --cap-strict: `needs` as a hard ceiling, over the ATTRIBUTED set (what
       emitted code does), never signature-only capabilities; see
       [March_driver.Cap_static.ceiling_findings]. *)
    let r = March_driver.Cap_static.ceiling_findings cap_static_input
        ~pre_opt:pre_opt_tir ~attribution:cap_attrib in
    if r.March_driver.Cap_static.count > 0 then begin
      print_cap_findings r.March_driver.Cap_static.findings;
      Printf.eprintf
        "%d capability ceiling violation(s). Every module's emitted code \
         must stay within its own `needs`.\n\
         Add the missing `needs` line to the module named above, or pass \
         `--no-cap-strict` to build without this check.\n%!"
        r.March_driver.Cap_static.count;
      exit 1
    end;
    (* Declared path scopes, embedded as a manifest so `forge cap run` can
       narrow its external sandbox to them (None when nothing is scoped). *)
    let cap_manifest =
      March_caps.Cap_scope.manifest_json
        (March_typecheck.Typecheck.declared_cap_scopes typecheck_env) in
    cap_state := Some (cap_attrib, cap_decls, cap_manifest)
    in
    let contract_decls = March_tir.Alloc_contract.collect desugared in
    (* A program with no entry point of its own (no `main`, no tests, no
       exports) gives DCE no roots, and codegen then fails open and keeps
       EVERY function: the whole prepended stdlib, ~8,000 of them, 45 MB of
       IR and minutes of llvm-emit + clang for a file whose only declaration
       is `fn f(x) = x + 1`.  Measured on a topology app compiled without its
       `--topology` digest (forge generates its `main`): 47 MB of IR and
       llvm-emit ~20x slower than the same app with the digest
       (specs/progress/2026-10-04-mainless-compile-emits-whole-stdlib.md).
       Root the functions this FILE declares instead, as the --cap-strict
       ceiling already does: they still compile, and what they reach comes
       along.  Not for a shared object, a hot-reload build or a JS/WASM-island
       target, whose roots are exports and symbols a loader looks up, nor when
       the file declares nothing (fail open as before). *)
    let mainless_roots =
      if !compile_so || !hot_reload_prefix <> None || is_js_target
         || parse_target !target_str = March_tir.Llvm_emit.Wasm32Unknown
         || March_tir.Dce.root_names ~fail_open:false tir <> []
      then []
      else begin
        let user_fns =
          user_fn_names_of ~stdlib_files:(stdlib_span_files stdlib_decls)
            desugared in
        let stdlib_mods = stdlib_module_names stdlib_decls in
        List.filter_map (fun (fn : March_tir.Tir.fn_def) ->
            let n = fn.March_tir.Tir.fn_name in
            if is_user_tir_fn ~user_fns ~stdlib_mods n then Some n else None)
          tir.March_tir.Tir.tm_fns
      end
    in
    (* A shell node keeps each of the program's own actors' spawn fn
       (`Counter_spawn`), which the optimiser otherwise inlines into its
       callers and drops, so it is in the shell identity table and a shell
       input's `spawn(Counter)` calls the NODE's: the actor then runs the
       node's handlers through the dispatch slot, and a deploy upgrades it
       like any other instance (Repl_jit.shell_compile refuses an input that
       would carry its own copy of an actor's handlers instead). *)
    let shell_spawn_roots =
      (* Every hot-reload build, the node AND its --compile-so patches: the
         kept spawn fns change what the optimiser inlines around them, and a
         deploy compares the two builds function by function.  Rooting them
         in the node only left e.g. `offers` a function of its own in the
         node but inlined away in the patch, so the deploy staged it and
         the node could not find it (`dlsym_failed offers`, two-node
         protocol_evolve). *)
      if !hot_reload_prefix = None then []
      else
        List.filter_map (fun (fn : March_tir.Tir.fn_def) ->
            let n = fn.March_tir.Tir.fn_name in
            let sfx = March_tir.Tir_names.actor_spawn_suffix in
            let nl = String.length n and sl = String.length sfx in
            if nl > sl && String.sub n (nl - sl) sl = sfx
               && March_tir.Hot_reload.is_slot_actor_dispatch
                    (String.sub n 0 (nl - sl) ^ March_tir.Tir_names.actor_dispatch_suffix)
               && List.exists (fun (d : March_tir.Tir.fn_def) ->
                   d.March_tir.Tir.fn_name
                   = String.sub n 0 (nl - sl) ^ March_tir.Tir_names.actor_dispatch_suffix)
                 tir.March_tir.Tir.tm_fns
            then Some n else None)
          tir.March_tir.Tir.tm_fns
    in
    let why_copies_tir = ref None and why_copies_pre = ref None in
    (match parse_target !target_str with
     | March_tir.Llvm_emit.(Wasm64Wasi | Wasm32Wasi | Wasm32Unknown | Js) ->
       March_tir.Unwind.supported := false
     | _ -> ());
    let pipe =
      try
      March_tir.Contract_pipeline.run
        ~snap:snap_tir ~stamp
        ~opt_snap:(fun label m ->
            Option.iter (fun c -> March_query.Query.Collector.observe c label m) !query_collector;
            if !dump_phases then
              phases := March_dump.Dump.tir_phase m label :: !phases)
        ~after_fusion:policy_audit ~before_opt
        ~before_perceus:(fun ~k_table:_ m -> if !why_copies || !why_copies_json then
                            why_copies_pre := Some m)
        ~after_perceus:(fun m -> if !why_copies || !why_copies_json then
                           why_copies_tir := Some m)
        ~wasm_island:(parse_target !target_str = March_tir.Llvm_emit.Wasm32Unknown)
        ~is_js:is_js_target ~hot_reload:(hr_config ()) ~iface_methods
        ~decls:contract_decls ~stamp_metrics:!do_timings
        (* --report-contracts judges functions nothing calls, so they must
           survive DCE and inlining to be judged at all.  Their BODIES are
           optimised exactly as always; only reachability changes, and the
           flag already skips code generation. *)
        ~extra_roots:(if !report_contracts
                      then List.map (fun (d : March_tir.Alloc_contract.decl_info) ->
                          d.March_tir.Alloc_contract.d_name) contract_decls
                      else mainless_roots @ shell_spawn_roots)
        ~opt:!opt_enabled tir
      with
      | March_tir.Tir_verify.Failed (stage, findings)
        when (match !query_req with Some r -> r.March_query.Query.sub = March_query.Query.Verify | None -> false) ->
        let module Q = March_query.Query in
        let stages = match !query_collector with
          | Some c -> List.map fst (Q.Collector.stages c) | None -> [] in
        exit (Q.print (Option.get !query_req) (Q.verify_answer ~stages ~failure:(Some (stage, findings))))
      | March_tir.Tir_verify.Failed (stage, findings) ->
        (* A malformed TIR module is a compiler bug, not a program error. *)
        prerr_endline (March_tir.Tir_verify.render ~stage findings);
        exit 3
      | March_tir.Mono.Repr_disagreement msg ->
        (* A real defect in the program or the stdlib manifest, not a compiler
           bug: render it as one clean error rather than letting it reach the
           `| exn ->` internal-compiler-error handler with a backtrace. *)
        Printf.eprintf "march: error: %s\n%!" msg;
        exit 1
    in
    let pre_opt_tir = pipe.March_tir.Contract_pipeline.pre_opt in
    let tir = pipe.March_tir.Contract_pipeline.final in
    let (cap_attrib, cap_decls, cap_manifest) =
      match !cap_state with Some s -> s | None -> assert false in
    (* @[vectorize] and @[no_alloc] diagnostics render through a fresh ctx
       (not the shared typecheck [errors], already drained and printed); a
       hard failure of either exits before any object file is written. *)
    let vectorize_diags =
      pipe.March_tir.Contract_pipeline.vectorize_diags
      @ pipe.March_tir.Contract_pipeline.contract_diags in
    List.iter (fun (d : March_errors.Errors.diagnostic) ->
        emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d))
      ) vectorize_diags;
    if List.exists (fun (d : March_errors.Errors.diagnostic) ->
        d.severity = March_errors.Errors.Error) vectorize_diags
    then exit 1;
    (* --why-copies: the copies Perceus could not avoid, in the user's own
       code, mapped back to source (lib/tir/copy_report.ml).  A report, like
       --report-contracts: no code generation, no binary. *)
    if !why_copies || !why_copies_json then begin
      let module C = March_tir.Copy_report in
      let is_user (sp : March_ast.Ast.span) =
        sp.March_ast.Ast.file = filename || List.mem sp.March_ast.Ast.file user_files in
      let sites = match !why_copies_tir with Some m -> C.analyze m | None -> [] in
      let decls = user_only_desugared.March_ast.Ast.mod_decls in
      let is_pure_call = match !why_copies_pre with
        | Some m -> C.pure_call_oracle m | None -> (fun _ -> false) in
      let seen = Hashtbl.create 16 in
      let diags = List.filter_map (fun (s : C.site) ->
          match March_tir.Provenance.effective_span s.C.host with
          | Some host_span when is_user host_span ->
            (match C.locate ~decls ~source:src ~is_pure_call ~host_span s with
             | Some l when not (Hashtbl.mem seen (l.C.call_arg, s.C.var)) ->
               Hashtbl.replace seen (l.C.call_arg, s.C.var) ();
               Some (C.diagnostic s l)
             | _ -> None)
          | _ -> None) sites in
      let diags = List.sort (fun (a : March_errors.Errors.diagnostic) b ->
          compare (a.span.March_ast.Ast.start_line, a.span.March_ast.Ast.start_col)
            (b.span.March_ast.Ast.start_line, b.span.March_ast.Ast.start_col)) diags in
      if !why_copies_json then
        List.iter (fun d -> print_string (March_errors.Errors.render_diagnostic_json d ^ "\n")) diags
      else if diags = [] then
        print_endline "No copies found: every value passed to a function that reuses it in place is its last use."
      else
        List.iter (fun d ->
            emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d)))
          diags;
      exit 0
    end;
    (* --report-contracts: the generation half of the contract feature.  Emits
       the same NDJSON shape --check-json does, with a fix placing @[no_alloc]
       directly before each verified-clean in-scope declaration's `fn` (see
       [contract_attr_fix] for where that is), and stops before code generation (no binary, no CAS artifact). *)
    if !report_contracts then begin
      let globs =
        List.filter (fun g -> g <> "")
          (String.split_on_char ',' !contract_scope) in
      let is_user (sp : March_ast.Ast.span) =
        let f = sp.March_ast.Ast.file in
        f = filename || f = "" || f = "<unknown>" || List.mem f user_files
      in
      let cands =
        March_tir.Alloc_contract.generation_candidates
          ~decls:contract_decls
          ~allocating:(Lazy.force pipe.March_tir.Contract_pipeline.allocating)
          ~retaining:(Lazy.force pipe.March_tir.Contract_pipeline.retaining)
          ~globs ~is_user tir
      in
      List.iter (fun ((d : March_tir.Alloc_contract.decl_info), form) ->
          let attr = March_tir.Alloc_contract.attr_of_form form in
          let verdict = match form with
            | March_tir.Alloc_contract.Transient ->
              "verified to retain nothing it allocates"
            | _ -> "verified allocation-free" in
          let diag : March_errors.Errors.diagnostic =
            { severity = March_errors.Errors.Hint;
              span = d.March_tir.Alloc_contract.d_name_span;
              message = Printf.sprintf
                  "`%s` is %s; add %s to keep it that way."
                  d.March_tir.Alloc_contract.d_name verdict attr;
              labels = []; notes = []; code = March_errors.Code.no_alloc_candidate;
              fix = Some (March_errors.Errors.fix (contract_attr_fix ~src ~filename ~read_file
                            d.March_tir.Alloc_contract.d_decl_span attr)) }
          in
          print_string (March_errors.Errors.render_diagnostic_json diag ^ "\n"))
        cands;
      exit 0
    end;
    (* RPC admission hashes (remote_ref_hashes constant-folding + the @main
       march_remote_register calls) must be IDENTICAL across SEPARATE client and
       server compilations of the same source.  Derive them uniformly from the
       PRE-opt TIR via hash_fn_def for ALL functions — never from the post-opt
       SCC hashes, which only a live (server-side) function receives while a
       caller-side function is usually dead-code-eliminated, so the two binaries
       would disagree.  Combined with alpha-normalized serialization this makes
       each hash a pure function of the function's normalized body + its callees'
       stable names, so a non-trivial body (one that calls stdlib functions)
       matches across binaries just like a trivial leaf does. *)
    let rpc_impl_hashes : (string, string) Hashtbl.t = Hashtbl.create 16 in
    let rpc_sig_hashes  : (string, string) Hashtbl.t = Hashtbl.create 16 in
    List.iter (fun (fn : March_tir.Tir.fn_def) ->
      let h = March_cas.Hash.hash_fn_def fn in
      Hashtbl.replace rpc_impl_hashes fn.March_tir.Tir.fn_name h.March_cas.Hash.impl_hash;
      Hashtbl.replace rpc_sig_hashes  fn.March_tir.Tir.fn_name h.March_cas.Hash.sig_hash
    ) pre_opt_tir.March_tir.Tir.tm_fns;
    (* Write all collected phases to march-phases/phases.json *)
    (if !dump_phases then
       March_dump.Dump.write_phases ~source_file:filename (List.rev !phases));
    if !dump_provenance then March_tir.Provenance.dump stdout;
    (* `march query` (A7): the pipeline queries answer here, where --dump-tir
       stops, before any IR is emitted. *)
    (match !query_req with
     | Some r when not (March_query.Query.is_cache_query r.March_query.Query.sub) ->
       let module Q = March_query.Query in
       let c = match !query_collector with Some c -> c | None -> Q.Collector.create (fun _ -> false) in
       let a = match r.Q.sub with
         | Q.Fn -> Q.fn_answer r c ~final:tir
         | Q.Origin -> Q.origin_answer r c ~final:tir
         | Q.Callers | Q.Callees -> Q.edges_answer r c ~final:tir
         | Q.Repr -> Q.repr_answer r ~final:tir ~k_table:pipe.March_tir.Contract_pipeline.k_table
         | Q.Verify -> Q.verify_answer ~stages:(List.map fst (Q.Collector.stages c)) ~failure:None
         | Q.Key | Q.Why_miss -> assert false in
       exit (Q.print r a)
     | _ -> ());
    if !dump_tir then begin
      List.iter (fun td ->
          Printf.printf "%s\n\n" (March_tir.Pp.string_of_type_def td)
        ) tir.tm_types;
      List.iter (fun fn ->
          Printf.printf "%s\n\n" (March_tir.Pp.string_of_fn_def fn)
        ) tir.tm_fns
    end else begin
      let target = parse_target !target_str in
      if !hot_reload_prefix <> None || !compile_so then begin
        match March_tir.Hcr_abi.of_target target with
        | Ok _ -> ()
        | Error msg ->
          Printf.eprintf "march: %s\n" msg;
          exit 1
      end;
      (* Everything but the header is independent of [ch], and a build asks
         for the manifest twice (the post-TIR key folds in [hcr_manifest ""],
         emission embeds [hcr_manifest ch]), so the per-function lines are
         built once, when the first three arguments are applied. *)
      let make_hcr_manifest hr_impl_hashes hr_abi remote_sig_hashes =
        if not !compile_so && !hot_reload_prefix = None then (fun _ch -> "") else begin
          (* Per-fn OWN cap closures, keyed by qualified name ("Mod.fn").
             fn_own_capability_closures returns each function's own caps
             (body/sig/extern), WITHOUT the module-wide `needs` merge that
             fn_capability_closures performs — that merge is what made the
             whole-artifact union app-invariant (Granularity revision,
             2026-07-04).  Caps are already normalized by Cap_lattice.normalize;
             sort here only for deterministic CSV output (List.sort does not
             mutate the underlying set). *)
          let fn_caps_tbl : (string, string list) Hashtbl.t = Hashtbl.create 16 in
          List.iter (fun (name, caps) -> Hashtbl.replace fn_caps_tbl name caps)
            (March_typecheck.Typecheck.fn_own_capability_closures typecheck_env);
          let caps_for name =
            (* Manifest names are TIR names.  An actor handler's TIR name is
               BARE ("Weeble_Zorp") while the typechecker keys its closure by
               the declaring module ("Sub.Weeble_Zorp") — two same-named actors
               in different modules must not share one closure.  Bridge the two
               spellings through [Handler_owner], the ownership channel lowering
               already records for exactly this reason; a top-level actor has no
               owner registered and hits the direct lookup. *)
            let key =
              if Hashtbl.mem fn_caps_tbl name then Some name
              else
                match March_tir.Handler_owner.owner_of name with
                | Some owner when Hashtbl.mem fn_caps_tbl (owner ^ "." ^ name) ->
                  Some (owner ^ "." ^ name)
                | _ -> None
            in
            match Option.bind key (Hashtbl.find_opt fn_caps_tbl) with
            | Some caps -> List.sort_uniq String.compare caps
            | None -> []
          in
          (* Build a reverse caller index: callee_name → sorted list of
             boundary caller names.  Walk the pre-opt TIR so that calls which
             the optimizer inlined away are still captured. *)
          let callee_to_callers : (string, string list) Hashtbl.t =
            Hashtbl.create 16
          in
          let add_caller ~callee ~caller =
            let prev = Option.value ~default:[]
                (Hashtbl.find_opt callee_to_callers callee) in
            Hashtbl.replace callee_to_callers callee (caller :: prev)
          in
          (* Recursively scan an expr for EApp calls to boundary functions. *)
          let rec scan_expr caller e =
            let open March_tir.Tir in
            match e with
            | EApp (callee_var, args) ->
              let cn = callee_var.v_name in
              if Hashtbl.mem hr_impl_hashes cn && cn <> caller then
                add_caller ~callee:cn ~caller;
              List.iter (scan_atom caller) args
            | ECallPtr (f, args) ->
              scan_atom caller f;
              List.iter (scan_atom caller) args
            | ELet (_, e1, e2) ->
              scan_expr caller e1; scan_expr caller e2
            | ELetRec (fns, body) ->
              List.iter (fun fd -> scan_expr caller fd.fn_body) fns;
              scan_expr caller body
            | ECase (a, brs, def) ->
              scan_atom caller a;
              List.iter (fun br -> scan_expr caller br.br_body) brs;
              Option.iter (scan_expr caller) def
            | ESeq (e1, e2) -> scan_expr caller e1; scan_expr caller e2
            | EAtom a -> scan_atom caller a
            | ETuple atoms -> List.iter (scan_atom caller) atoms
            | ERecord fields -> List.iter (fun (_, a) -> scan_atom caller a) fields
            | EField (a, _) -> scan_atom caller a
            | EUpdate (a, fields) ->
              scan_atom caller a;
              List.iter (fun (_, av) -> scan_atom caller av) fields
            | EAlloc (_, args) -> List.iter (scan_atom caller) args
            | EStackAlloc (_, args) -> List.iter (scan_atom caller) args
            | EFree a | EIncRC a | EDecRC a
            | EAtomicIncRC a | EAtomicDecRC a -> scan_atom caller a
            | EReuse (a, _, args) ->
              scan_atom caller a;
              List.iter (scan_atom caller) args
            | EAllocHole (tok, _, args, _) ->
              Option.iter (scan_atom caller) tok;
              List.iter (scan_atom caller) args
            | ESetField (o, _, v) -> scan_atom caller o; scan_atom caller v
          (* A closure's code is named as an atom (`alloc $Clo_..($lam9$apply$3,
             ...)`), never called by name: record the fn that BUILDS it as
             its caller too.  Without the edge forge's planner
             (Deploy_plan.undeliverable) saw a changed lambda with no caller
             and planned a restart for any edit inside a role body's
             closure, although the slot that builds the closure changes with
             it (its hash folds the lambda in) and its patch carries the new
             lambda code.  Only for unslotted bare callees (lifted lambdas,
             join points): a slot's `callers:` is signed into ACTIVATE and
             capped, and a slot is reached by its own activation anyway. *)
          and scan_atom caller a =
            match a, hr_config () with
            | March_tir.Tir.AVar v, Some cfg ->
              let cn = v.March_tir.Tir.v_name in
              if cn <> caller
                 && Hashtbl.mem hr_impl_hashes cn
                 && String.equal (March_tir.Hot_reload.module_of_name cn) ""
                 && not (March_tir.Hot_reload.is_slot_fn cfg cn)
              then add_caller ~callee:cn ~caller
            | _ -> ()
          in
          (* Scan every boundary function's body in pre-opt TIR. *)
          List.iter (fun (fd : March_tir.Tir.fn_def) ->
            if Hashtbl.mem hr_impl_hashes fd.fn_name then
              scan_expr fd.fn_name fd.fn_body
          ) pre_opt_tir.March_tir.Tir.tm_fns;
          (* Deduplicate and sort each callers list for deterministic output. *)
          Hashtbl.iter (fun callee callers ->
            let deduped = List.sort_uniq String.compare callers in
            Hashtbl.replace callee_to_callers callee deduped
          ) callee_to_callers;
          let oc = Buffer.create 1024 in
             List.iter (fun (name, impl_h) ->
               (* A capture-release function ([Drop.run]'s [$clodrop$<clo>]) is
                  reached only through the registry main fills at start-up; a
                  patch never registers one, so no deploy can deliver or need
                  it.  Its name carries the lambda counter, so a one-line edit
                  renames and "changes" them wholesale, and the planner would
                  count each as an undeliverable change (restart).  Not listed. *)
               if String.starts_with ~prefix:March_tir.Tir_names.clo_drop_fn_prefix name then () else
               (* sig_hash is the slot ABI hash (type + borrow modes,
                  [hr_abi_sigs]); `tsig=` (the type-only hash) and `modes=`
                  let forge name what changed when the two builds' ABI
                  hashes differ only by a mode. *)
               let (sig_h, abi_fields) =
                 match Hashtbl.find_opt hr_abi name, Hashtbl.find_opt remote_sig_hashes name with
                 | Some (h, modes), Some tsig ->
                   (* `logic=` (reflection §7.2, I9): the function's D17
                      logic hash, present only for a reflected function a
                      proof of this build unfolded; sig_hash already folds
                      it in (March_cas.Hash.hcr_slot_sig_hash), and forge
                      reads it to name a refused body change. *)
                   let logic =
                     match March_refinecheck.Reflect_state.used_logic_hash_of_name name with
                     | Some l -> " logic=" ^ l
                     | None -> "" in
                   (h, Printf.sprintf " tsig=%s modes=%s%s" tsig modes logic)
                 | _, ts -> (Option.value ~default:"" ts, "") in
               let callers_field =
                 match Hashtbl.find_opt callee_to_callers name with
                 | Some (_ :: _ as cs) -> " callers:" ^ String.concat "," cs
                 | _ -> ""
               in
               let caps_field = "caps=" ^ String.concat "," (caps_for name) in
               Printf.bprintf oc "%s %s %s%s%s %s\n" name impl_h sig_h callers_field abi_fields caps_field
             ) (Hashtbl.to_seq hr_impl_hashes |> List.of_seq |> List.sort compare);
             (* DD build step 10: one ROLE line per role with a grant, its
                FULL closure from the solve check_role_grants runs (section
                5, "Admission": a changed function's own caps miss a patch
                that calls an existing, more powerful helper).  `via=` carries
                each cap's reach chain for the deploy diagnostic. *)
             List.iter (fun (role, caps, chains) ->
               let via =
                 if chains = [] then ""
                 else
                   " via=" ^ String.concat ";"
                     (List.map (fun (c, chain) -> c ^ ":" ^ String.concat ">" chain) chains)
               in
               Printf.bprintf oc "ROLE %s caps=%s%s\n" role (String.concat "," caps) via
             ) (March_typecheck.Typecheck.role_capability_closures typecheck_env);
             let body = Buffer.contents oc in
             fun ch ->
             let oc = Buffer.create (String.length body + 1024) in
             (match March_tir.Hcr_abi.of_target target with
              | Ok abi ->
                Printf.bprintf oc
                  "# march-hcr-manifest v2\n# cas_hash %s\n# target %s\n# hcr_abi %s\n# module_prefix %s\n"
                  ch abi.canonical_target (March_tir.Hcr_abi.abi_id abi)
                  (Option.value ~default:"" !hot_reload_prefix);
                (* The standard library this artifact was compiled against:
                   the digest of its source ([stdlib_source_hash], the same
                   one that keys the CAS).  A stdlib actor has no dispatch
                   slot (Hot_reload.is_slot_actor_dispatch), so a patch can
                   never deliver a stdlib change; forge compares this line
                   with the running build's and asks for a restart instead
                   of activating nothing (deploy --plan, deploy hot). *)
                (match stdlib_source_hash () with
                 | Some (_, h, _) -> Printf.bprintf oc "# stdlib_hash %s\n" h
                 | None -> ());
                (* The patch's own dispatch slots ([Hot_reload.is_slot_fn]).
                   A slot's impl_hash stops at a slot callee, so when the
                   running build has no slot for one (a function new since
                   its last restart: a patch calls its own copy of it),
                   that callee's change is in no caller's hash; the deploy
                   redeploys its callers to carry it
                   (Cmd_deploy_hot.unslotted_carriers). *)
                (match hr_config () with
                 | Some cfg ->
                   let slots =
                     Hashtbl.fold (fun n _ acc ->
                         if March_tir.Hot_reload.is_slot_fn cfg n then n :: acc else acc)
                       hr_impl_hashes []
                     |> List.sort String.compare in
                   Printf.bprintf oc "# slots %s\n" (String.concat "," slots)
                 | None -> ());
              | Error _ ->
                Printf.bprintf oc "# march-hcr-manifest v1\n# cas_hash %s\n" ch);
             Buffer.add_string oc body;
             Buffer.contents oc
        end in
      let hcr_schemas =
          (* The laws --accept-unproved names for one actor, as written into
             its schema: "state", a handler name, or "*" for every law.  The
             image is signed, so the server's audit line for the activation
             records the override (it copies this list). *)
          let accepted_laws actor =
            List.sort_uniq compare (List.filter_map (fun e ->
                if e = actor then Some "*"
                else
                  let pre = actor ^ "." in
                  let n = String.length pre in
                  if String.length e > n && String.sub e 0 n = pre
                  then Some (String.sub e n (String.length e - n)) else None)
                !accept_unproved) in
          let pred_to_string = hcr_pred_to_string in
          (* A refinement's predicate with its binder (and, for a handler
             parameter, its sibling parameters) renamed by [env]: the shape
             [pred_to_string] accepts, so anything outside it is left alone
             and rejected there. *)
          let rec rename env (e : March_ast.Ast.expr) : March_ast.Ast.expr =
            let open March_ast.Ast in
            match e with
            | EVar v -> (match List.assoc_opt v.txt env with
                | Some n -> EVar { v with txt = n } | None -> e)
            | EField (b, f, sp) -> EField (rename env b, f, sp)
            | EApp (f, args, sp) -> EApp (f, List.map (rename env) args, sp)
            | other -> other
          in
          let rec refinement_of (t : March_ast.Ast.ty) =
            match t with
            | March_ast.Ast.TyRefine (_, b, p) ->
              Some ((match b with Some n -> n.March_ast.Ast.txt | None -> "_"), p)
            | March_ast.Ast.TyLinear (_, t) -> refinement_of t
            | _ -> None
          in
          (* [Some s] the predicate text, [None] unrefined; [unsupported] is
             set when a refinement exists but cannot be written down, so the
             deploy gate refuses instead of reading it as absent. *)
          let render unsupported ~own env (t : March_ast.Ast.ty option) =
            match Option.bind t refinement_of with
            | None -> None
            | Some (b, p) ->
              (try Some (pred_to_string (rename ((b, own) :: env) p))
               with Invalid_argument _ -> unsupported := true; None)
          in
          (* State field refinements as predicates over bare field names, as
             @invariant is written; handler parameter refinements over the
             positional names p0, p1, ... so a renamed parameter compares
             equal across versions. *)
          let field_refines (adef : March_ast.Ast.actor_def) unsupported =
            List.map (fun (f : March_ast.Ast.field) ->
                let n = f.March_ast.Ast.fld_name.March_ast.Ast.txt in
                (n, render unsupported ~own:n [] (Some f.March_ast.Ast.fld_ty)))
              adef.March_ast.Ast.actor_state
          in
          let handler_refines (adef : March_ast.Ast.actor_def) unsupported =
            List.map (fun (h : March_ast.Ast.actor_handler) ->
                let names = List.mapi (fun i (p : March_ast.Ast.param) ->
                    (p.March_ast.Ast.param_name.March_ast.Ast.txt, Printf.sprintf "p%d" i))
                    h.March_ast.Ast.ah_params in
                (h.March_ast.Ast.ah_msg.March_ast.Ast.txt,
                 List.mapi (fun i (p : March_ast.Ast.param) ->
                     render unsupported ~own:(Printf.sprintf "p%d" i) names
                       p.March_ast.Ast.param_ty)
                   h.March_ast.Ast.ah_params))
              adef.March_ast.Ast.actor_handlers
          in
          (* H7: each handler's actor-message tag, as codegen installs it
             (the same table over the same final module emit_module gets),
             so the deploy gate can compare it with the running version's
             (Schema_diff.tag_check).  Forced only when an actor is written. *)
          let msg_tags = lazy (
            let types = tir.March_tir.Tir.tm_types in
            March_tir.Llvm_toplevel.actor_msg_tag_table
              ~pins:(March_tir.Llvm_toplevel.current_migrate_pins types) types) in
          let msg_tag actor cn =
            let tbl = Lazy.force msg_tags in
            let key = actor ^ "_Msg." ^ cn in
            match Hashtbl.find_opt tbl key with
            | Some t -> Some t
            | None ->
              (* A module-qualified declaration: the unique key ending in it. *)
              let sfx = "." ^ key in
              let sl = String.length sfx in
              (match Hashtbl.fold (fun k t acc ->
                   let kl = String.length k in
                   if kl > sl && String.sub k (kl - sl) sl = sfx then t :: acc else acc)
                   tbl [] with
               | [ t ] -> Some t
               | _ -> None) in
          let tag_field actor cn = match msg_tag actor cn with
            | Some t -> Printf.sprintf {|,"tag":%d|} t
            | None -> "" in
          let oc = Buffer.create 1024 in
            Printf.bprintf oc "{\n";
            List.iteri (fun i (actor_name, fields) ->
                let adef = List.assoc_opt actor_name actor_defs in
                let unsupported = ref false in
                let frefs = match adef with
                  | Some a -> field_refines a unsupported | None -> [] in
                let hrefs = match adef with
                  | Some a -> handler_refines a unsupported | None -> [] in
                let field_lines =
                  if fields = [] then "[]"
                  else "[\n" ^
                    String.concat ",\n" (List.map (fun (fname, fty) ->
                      match Option.join (List.assoc_opt fname frefs) with
                      | Some r ->
                        Printf.sprintf {|      {"name":%S,"ty":%S,"refine":%S}|} fname
                          (ty_to_schema_str fty) r
                      | None ->
                        Printf.sprintf {|      {"name":%S,"ty":%S}|} fname (ty_to_schema_str fty)
                    ) fields) ^ "\n    ]"
                in
                let compat = Option.value ~default:"full"
                    (List.assoc_opt actor_name actor_compat_map) in
                let invariant_line = match List.assoc_opt actor_name actor_invariant_map with
                  | None -> ""
                  | Some e ->
                    (try Printf.sprintf "    \"invariant\": %S,\n" (pred_to_string e)
                     with Invalid_argument _ ->
                       (* Recorded, not dropped: forge's deploy gate refuses an
                          actor whose invariant it cannot check.  The build
                          already said so at the invariant
                          (hcr_invariant_diags). *)
                       "    \"invariant_unsupported\": true,\n")
                in
                (* [contracts] marks a schema written by a compiler that records
                   refinements, so a baseline without it is known not to say. *)
                let contracts_line =
                  "    \"contracts\": 1,\n"
                  ^ (if !unsupported then "    \"refine_unsupported\": true,\n" else "")
                  ^ (match accepted_laws actor_name with
                     | [] -> ""
                     | ls -> Printf.sprintf "    \"accepted_unproved\": [%s],\n"
                               (String.concat ", " (List.map (Printf.sprintf "%S") ls))) in
                let ctor_list ctors =
                  "[" ^ String.concat ", " (List.map (fun (cn, tys) ->
                      Printf.sprintf {|{"name":%S,"params":[%s]%s}|} cn
                        (String.concat "," (List.map (fun t ->
                             Printf.sprintf "%S" (ty_to_schema_str t)) tys))
                        (tag_field actor_name cn)) ctors) ^ "]" in
                let handler_list ctors =
                  "[" ^ String.concat ", " (List.map (fun (cn, tys) ->
                      let params = String.concat "," (List.map (fun t ->
                          Printf.sprintf "%S" (ty_to_schema_str t)) tys) in
                      let tag = tag_field actor_name cn in
                      match List.assoc_opt cn hrefs with
                      | Some rs when List.exists Option.is_some rs ->
                        Printf.sprintf {|{"name":%S,"params":[%s],"refines":[%s]%s}|} cn params
                          (String.concat "," (List.map (function
                               | Some r -> Printf.sprintf "%S" r | None -> "null") rs))
                          tag
                      | _ -> Printf.sprintf {|{"name":%S,"params":[%s]%s}|} cn params tag) ctors)
                  ^ "]" in
                let handlers_line = match List.assoc_opt actor_name actor_handlers with
                  | None -> ""
                  | Some c -> Printf.sprintf "    \"handlers\": %s,\n" (handler_list c) in
                let mm_line = match List.assoc_opt actor_name actor_migrate_msg_from with
                  | None -> ""
                  | Some c -> Printf.sprintf "    \"migrate_msg_from\": %s,\n" (ctor_list c) in
                (* M11: whether this build's migrate_state was derived from the
                   deployed schema, or why it could not be, for the deploy gate. *)
                let derive_line =
                  match List.assoc_opt actor_name
                          !March_desugar.Desugar_migrate_derive.report with
                  | Some (March_desugar.Desugar_migrate_derive.Derived added) ->
                    Printf.sprintf "    \"migrate_derived\": [%s],\n"
                      (String.concat ", " (List.map (Printf.sprintf "%S") added))
                  | Some (March_desugar.Desugar_migrate_derive.Not_derived why) ->
                    Printf.sprintf "    \"migrate_not_derived\": %S,\n" why
                  | None -> "" in
                (* Derived rollbacks (todo 2026-11-08-hcr-derive-rollback-state):
                   the shape this build's proved derived rollback returns to,
                   so the rollback deploy can derive its migration; and the
                   fields a drop-only migration (that rollback) drops. *)
                let names_json l =
                  String.concat ", " (List.map Schema_migration.json_string l) in
                let derive_line =
                  derive_line
                  ^ (match List.assoc_opt actor_name !March_desugar.Desugar_migrate_derive.rollbacks with
                     | Some keeps -> Printf.sprintf "    \"rollback_derived\": [%s],\n" (names_json keeps)
                     | None -> "")
                  ^ (match List.assoc_opt actor_name !March_desugar.Desugar_migrate_derive.drops with
                     | Some ds -> Printf.sprintf "    \"migrate_derived_drops\": [%s],\n" (names_json ds)
                     | None -> "")
                  (* --hcr-drop: removed fields the derived migration drops by
                     consent.  In the signed image, so the server's audit line
                     for the activation records it. *)
                  ^ (match List.assoc_opt actor_name !March_desugar.Desugar_migrate_derive.consented with
                     | Some ds -> Printf.sprintf "    \"migrate_drops_consented\": [%s],\n" (names_json ds)
                     | None -> "")
                  (* Migrate clauses (todo 2026-11-06-hcr-derive-field-rename):
                     the fields the clause gave, the renames (new field <-
                     deployed field), and the renames a derived rollback
                     undoes (field returned to <- field of this state). *)
                  ^ (let pairs l =
                       String.concat ", "
                         (List.map (fun (a, b) ->
                              Printf.sprintf "[%s, %s]" (Schema_migration.json_string a)
                                (Schema_migration.json_string b)) l) in
                     let module D = March_desugar.Desugar_migrate_derive in
                     (match List.assoc_opt actor_name !D.clause_fields with
                      | Some fs -> Printf.sprintf "    \"migrate_clause\": [%s],\n" (names_json fs)
                      | None -> "")
                     ^ (match List.assoc_opt actor_name !D.moves with
                        | Some ms -> Printf.sprintf "    \"migrate_derived_moves\": [%s],\n" (pairs ms)
                        | None -> "")
                     ^ (match List.assoc_opt actor_name !D.rollback_moves with
                        | Some ms -> Printf.sprintf "    \"rollback_derived_moves\": [%s],\n" (pairs ms)
                        | None -> "")) in
                (* H3: a `@compat(simulation)` actor's handler bodies, as
                   source, so the NEXT build can check that migrating
                   commutes with handling (Desugar_simulation). *)
                let steps_line =
                  match adef with
                  | Some a when compat = March_desugar.Desugar_simulation.compat ->
                    Printf.sprintf "    \"steps\": [%s],\n"
                      (String.concat ", "
                         (List.map (fun (h : March_ast.Ast.actor_handler) ->
                              Printf.sprintf {|{"msg":%s,"params":[%s],"body":%s}|}
                                (Schema_migration.json_string h.March_ast.Ast.ah_msg.March_ast.Ast.txt)
                                (String.concat ","
                                   (List.map (fun (p : March_ast.Ast.param) ->
                                        Schema_migration.json_string
                                          p.March_ast.Ast.param_name.March_ast.Ast.txt)
                                       h.March_ast.Ast.ah_params))
                                (Schema_migration.json_string
                                   (March_format.Format.expr_inline h.March_ast.Ast.ah_body)))
                             a.March_ast.Ast.actor_handlers))
                  | _ -> "" in
                Printf.bprintf oc
                  "  %S: {\n    \"compat\": %S,\n%s%s%s%s%s%s    \"state_fields\": %s\n  }%s\n"
                  actor_name compat contracts_line invariant_line handlers_line mm_line derive_line
                  steps_line field_lines
                  (if i < List.length actor_schemas - 1 then "," else "")
              ) actor_schemas;
            Printf.bprintf oc "}\n";
            Buffer.contents oc
      in
      let embed_hcr_metadata manifest ir =
        if !hot_reload_prefix = None then ir else
        let global name value = Printf.sprintf
            "\n@%s = constant [%d x i8] c\"%s\\00\"\n"
            name (String.length value + 1) (March_tir.Llvm_ctx.llvm_escape_string value) in
        ir ^ global "__march_hcr_schemas" hcr_schemas
           ^ global "__march_hcr_manifest" manifest
      in
      let basename = Filename.remove_extension filename in
      let ll_file  = basename ^ ".ll" in
      (* The IR is written to a per-process temp beside [ll_file] and only
         renamed onto it once clang is done with it.  Writing [ll_file]
         directly raced: two concurrent compiles of the SAME source (different
         -o / --opt, e.g. test/dune's native_qctor_collision and its _opt0
         twin) truncated and rewrote the one shared path while the other's
         clang was still reading it, which linked a half-written module
         ("Undefined symbols: _main").  rename(2) within a directory is atomic
         and replaces the target even when it is read-only (Dune's source-tree
         sandbox), so each compile links its own complete IR and the last one
         to finish leaves its IR at [ll_file], where tests and tooling read
         it. *)
      let ll_tmp = Printf.sprintf "%s.%d.tmp.ll" basename (Unix.getpid ()) in
      let publish_ll () =
        if Sys.file_exists ll_tmp then
          try Sys.rename ll_tmp ll_file
          with Sys_error _ -> (try Sys.remove ll_tmp with Sys_error _ -> ())
      in
      (* Write [ir] to the temp and arrange for it to reach [ll_file] on every
         way out — the clang-failure and missing-runtime paths [exit 1], and
         an uncaught exception runs at_exit too — so a failed build still
         leaves its IR for debugging and never leaves a [*.tmp.ll] behind. *)
      let write_ll_tmp ir =
        (* A crashed run with a recycled pid could have left this exact name,
           read-only under Dune's sandbox; it is always our own output. *)
        if Sys.file_exists ll_tmp then Sys.remove ll_tmp;
        let oc = open_out ll_tmp in
        output_string oc ir;
        close_out oc;
        at_exit publish_ll
      in
      (* MARCH_UNITS: the units after the first, each written to a
         per-process temp like [ll_tmp] and left beside [ll_file] as
         `<basename>.u<k>.ll` on every way out.  The temps' names, in unit
         order.  A `.u<k>.ll` a previous build with more units left is
         removed, so the files on disk are one build's. *)
      let write_unit_lls (irs : string list) : string list =
        let unit_ll k = Printf.sprintf "%s.u%d.ll" basename k in
        let lls = List.mapi (fun i ir ->
            let k = i + 1 in
            let tmp = Printf.sprintf "%s.%d.u%d.tmp.ll" basename (Unix.getpid ()) k in
            if Sys.file_exists tmp then Sys.remove tmp;
            let oc = open_out tmp in
            output_string oc ir;
            close_out oc;
            at_exit (fun () ->
                if Sys.file_exists tmp then
                  try Sys.rename tmp (unit_ll k)
                  with Sys_error _ -> (try Sys.remove tmp with Sys_error _ -> ()));
            tmp) irs in
        if irs <> [] then begin
          let k = ref (List.length irs + 1) in
          while Sys.file_exists (unit_ll !k) do
            (try Sys.remove (unit_ll !k) with Sys_error _ -> ());
            incr k
          done
        end;
        lls
      in
      if !do_compile then begin
        let is_wasm = March_tir.Llvm_emit.is_wasm_target target in
        let out_bin =
          if !output_file <> "" then !output_file
          else if is_wasm then basename ^ ".wasm"
          else if target = March_tir.Llvm_emit.Js then basename ^ ".mjs"
          else basename
        in
        prepare_output_path out_bin;
        (* JS target: skip LLVM/clang entirely *)
        if target = March_tir.Llvm_emit.Js then begin
          let tir_for_js = if !opt_enabled then March_tir.Opt.run tir else tir in
          (* Emit only what the entry's own `main` reaches.  The default DCE
             roots every `*.main`, so a library module's main (a game's
             desktop entry beside its browser one) kept its C-backed externs
             alive and failed the JS build. *)
          let tir_for_js =
            if tir_for_js.March_tir.Tir.tm_tests <> [] then
              (* --test: the output runs the tests, not `main` (issue
                 #1176), so root at them and their setup blocks; rooting
                 at `main` alone pruned every test away. *)
              March_tir.Dce.prune_unreachable
                ~roots:(List.map fst tir_for_js.March_tir.Tir.tm_tests
                        @ [ March_tir.Tir_names.setup_fn_name;
                            March_tir.Tir_names.setup_all_fn_name ])
                tir_for_js
            else
              match March_tir.Tir_names.entry_main_of_names
                      (List.map (fun (fn : March_tir.Tir.fn_def) -> fn.fn_name)
                         tir_for_js.March_tir.Tir.tm_fns) with
              | Some entry -> March_tir.Dce.prune_unreachable ~roots:[ entry ] tir_for_js
              | None -> tir_for_js in
          (* Collect source lines from user AST for source map generation.
             user_ast = desugared before stdlib injection, so only user functions. *)
          let rec collect_fn_lines prefix = function
            | [] -> []
            | March_ast.Ast.DFn (def, _) :: rest ->
              let name = prefix ^ def.fn_name.txt in
              let line = def.fn_name.span.start_line in
              (name, line) :: collect_fn_lines prefix rest
            | March_ast.Ast.DMod (nm, _, sub, _) :: rest ->
              collect_fn_lines (prefix ^ nm.txt ^ ".") sub
              @ collect_fn_lines prefix rest
            | _ :: rest -> collect_fn_lines prefix rest
          in
          let fn_lines =
            collect_fn_lines "" user_ast.March_ast.Ast.mod_decls
          in
          let (js, map_opt) =
            (try March_tir.Js_emit.emit_module ~source_file:filename ~fn_lines ~int_check:!js_int_check tir_for_js
             with March_tir.Js_emit.Js_emit_error msgs ->
               List.iter (fun msg -> Printf.eprintf "%s\n" msg) msgs;
               exit 1)
          in
          (* Write source map if available, and append sourceMappingURL to JS *)
          let map_name = Filename.basename out_bin ^ ".map" in
          let js = match map_opt with
            | None -> js
            | Some map_json ->
              let map_path = Filename.concat (Filename.dirname out_bin) map_name in
              (* The map is a debugging aid: failing to write it is a warning,
                 and the output then names no map it cannot find. *)
              (match
                 let oc2 = open_out_bin map_path in
                 Fun.protect ~finally:(fun () -> close_out_noerr oc2)
                   (fun () -> output_string oc2 map_json; close_out oc2)
               with
               | () -> js ^ "//# sourceMappingURL=" ^ map_name ^ "\n"
               | exception Sys_error msg ->
                 Printf.eprintf "march: warning: cannot write the source map %s: %s\n%!"
                   map_path msg;
                 js)
          in
          write_output_file out_bin js;
          (* Put every module the output imports beside it, unless
             --no-copy-runtime is given (e.g. when dune manages them). *)
          if not !no_copy_runtime then bundle_js_modules ~src_file:filename ~out_bin;
          Printf.eprintf "compiled %s\n" out_bin
        end else begin
        (* CAS: check for a cached binary before running clang *)
        let target_label = cas_target_label target in
        let store = March_cas.Cas.create ~project_root:(Sys.getcwd ()) () in
        let h_sccs = March_cas.Pipeline.hash_module tir in
        (* Its own stamp so --timings does not fold the SCC build + Merkle
           hashing into the next stamp (llvm-emit, or nothing on a cache hit). *)
        stamp "cas-hash";
        let mod_hash = String.concat "" (List.map March_cas.Pipeline.scc_impl_hash h_sccs) in
        (* The scope manifest is embedded by emit_module but is not part of
           the TIR, so two programs whose code is identical and whose `needs`
           scopes differ hashed alike and shared one cached binary — a scoped
           build could reuse an unscoped artifact (no manifest: silently
           unrestricted) or the reverse.  Folded in only when present, so an
           unscoped program's key is unchanged. *)
        let mod_hash = match cap_manifest with
          | None -> mod_hash
          | Some j -> mod_hash ^ "|capscope:" ^ j in
        (* Same hole, other emitted strings.  The per-SCC impl hashes cover
           function bodies and type layouts but not the module NAME — the
           entry module's own functions are unprefixed in TIR — nor the
           capability-attribution inputs.  Yet emit_module writes both into
           the binary: one [__march_capfrom_CAP__OWNER] /
           [__march_capdecl_CAP__OWNER] marker per (cap, owner) row, with the
           entry module's rows owned by [tm_name] (and a WASM island's
           exports are found through [tm_name] too).  Two programs differing
           only in module name, or only in a `needs` line, hashed alike, and
           the second was served the first one's binary carrying the FIRST
           module's markers — so `forge cap inspect/run`, `forge audit` and
           `march caps` reported another module's capabilities.  The marker
           rows emit_module filters from these lists are a pure function of
           them plus the (already-keyed) code, so keying the lists covers
           exactly what is emitted. *)
        let mod_hash =
          let rows tag l =
            String.concat ","
              (List.map (fun (cap, owner) -> tag ^ cap ^ "__" ^ owner)
                 (List.sort_uniq compare l)) in
          String.concat "|"
            [ mod_hash; "module:" ^ tir.March_tir.Tir.tm_name;
              rows "capfrom:" cap_attrib; rows "capdecl:" cap_decls ] in
        if !dump_impl_hashes then write_impl_hashes basename h_sccs;
        (if Sys.getenv_opt "MARCH_DEBUG_CASFLAGS" = Some "2" then
           List.iter (fun sc ->
             let nm = match sc with
               | March_cas.Pipeline.HSingle { hs_hdef } ->
                 (match hs_hdef.March_cas.Cas.hd_def with
                  | March_cas.Cas.FnDef fd -> fd.March_tir.Tir.fn_name
                  | March_cas.Cas.TypeDef _ -> "<type>")
               | March_cas.Pipeline.HGroup { hg_hdefs; _ } ->
                 "{" ^ String.concat "," (List.map (fun (hd : March_cas.Cas.hashed_def) ->
                   match hd.March_cas.Cas.hd_def with
                   | March_cas.Cas.FnDef fd -> fd.March_tir.Tir.fn_name
                   | March_cas.Cas.TypeDef _ -> "<type>") hg_hdefs) ^ "}" in
             Printf.eprintf "MARCH_SCC: %s %s\n" (March_cas.Pipeline.scc_impl_hash sc) nm)
             h_sccs);
        (* Hot Code Reload: per-function impl_hash map (qualified fn name →
           64-char hex Merkle root) so the baseline dispatch-table publish can
           carry real hashes instead of null. Built from the same CAS hashing
           that keys the artifact cache; only consulted when --hot-reload is on. *)
        let hr_impl_hashes : (string, string) Hashtbl.t = Hashtbl.create 16 in
        (* L4 remote registry: sig_hash map for remote_ref_hashes constant folding. *)
        let remote_sig_hashes : (string, string) Hashtbl.t = Hashtbl.create 16 in
        (* HCR reload-identity hash is NON-TRANSITIVE, unlike the CAS key.
           hd.hd_impl_hash is the transitive Merkle root (folds in callees' and
           types' hashes) used to key the compilation cache — correct for
           incremental builds.  But it is WRONG as a hot-reload slot identity:
           changing one leaf function changes the transitive hash of every
           caller up to `main`, so a leaf-only hot deploy would flag (and try to
           swap) the whole caller chain, including the running entry point.
           For the reloadable-slot baseline we instead publish the per-function
           hash (sig+body only, via Hash.hash_fn_def) so a leaf change touches
           only that leaf's slot.  This matches the fallback passes below, which
           already hash leftover functions non-transitively. *)
        let add_hdef (hd : March_cas.Cas.hashed_def) =
          match hd.March_cas.Cas.hd_def with
          | March_cas.Cas.FnDef fd ->
            let h = March_cas.Hash.hash_fn_def fd in
            Hashtbl.replace hr_impl_hashes fd.March_tir.Tir.fn_name
              h.March_cas.Hash.impl_hash;
            Hashtbl.replace remote_sig_hashes fd.March_tir.Tir.fn_name
              h.March_cas.Hash.sig_hash
          | March_cas.Cas.TypeDef _ -> ()
        in
        List.iter (function
          | March_cas.Pipeline.HSingle { hs_hdef } -> add_hdef hs_hdef
          | March_cas.Pipeline.HGroup { hg_hdefs; _ } -> List.iter add_hdef hg_hdefs)
          h_sccs;
        (* For __rpc_stub base functions inlined by opt (no post-opt entry),
           fall back to pre-opt hashes so stub_setup can emit register calls. *)
        let () =
          let stub_suffix = "__rpc_stub" in
          let slen = String.length stub_suffix in
          let pre_fns = pre_opt_tir.March_tir.Tir.tm_fns in
          let pre_fn_tbl = Hashtbl.create 16 in
          List.iter (fun fd -> Hashtbl.replace pre_fn_tbl fd.March_tir.Tir.fn_name fd) pre_fns;
          List.iter (fun (fn : March_tir.Tir.fn_def) ->
            let n = fn.March_tir.Tir.fn_name in
            let nl = String.length n in
            if nl > slen && String.sub n (nl - slen) slen = stub_suffix then begin
              let base = String.sub n 0 (nl - slen) in
              if not (Hashtbl.mem hr_impl_hashes base) then
                match Hashtbl.find_opt pre_fn_tbl base with
                | Some base_fn ->
                  let h = March_cas.Hash.hash_fn_def base_fn in
                  Hashtbl.replace hr_impl_hashes base h.March_cas.Hash.impl_hash;
                  Hashtbl.replace remote_sig_hashes base h.March_cas.Hash.sig_hash
                | None -> ()
            end
          ) pre_fns;
          (* Pass 2: hash all remaining pre-opt functions so remote_ref_hashes
             constant-folding works even when the optimizer eliminated them
             (e.g. a pfn only referenced from the caller side, not the server). *)
          List.iter (fun (fn : March_tir.Tir.fn_def) ->
            let n = fn.March_tir.Tir.fn_name in
            if not (Hashtbl.mem hr_impl_hashes n) then begin
              let h = March_cas.Hash.hash_fn_def fn in
              Hashtbl.replace hr_impl_hashes n h.March_cas.Hash.impl_hash;
              Hashtbl.replace remote_sig_hashes n h.March_cas.Hash.sig_hash
            end
          ) pre_fns
        in
        (match hr_config () with
         | None -> ()
         | Some cfg ->
           hr_slot_hashes ~cfg ~pre_opt:pre_opt_tir tir hr_impl_hashes;
           hr_store_sources ~cfg ~store ~decls:desugared.March_ast.Ast.mod_decls hr_impl_hashes);
        let hr_type_sigs = hr_canon_type_sigs ~pre_opt:pre_opt_tir tir remote_sig_hashes in
        let hr_abi = hr_abi_sigs ~tir ~borrow_map:pipe.March_tir.Contract_pipeline.borrow_map
            hr_type_sigs in
        hr_sync_work_sigs ~from:hr_type_sigs remote_sig_hashes;
        let hr_sig_hashes = hr_sig_table hr_abi in
        let hcr_manifest = make_hcr_manifest hr_impl_hashes hr_abi hr_type_sigs in
        let mod_hash = if !hot_reload_prefix = None then mod_hash else
          mod_hash ^ "|hcr-metadata:" ^ hcr_schemas ^ hcr_manifest "" in
        (* Post-TIR cache: same key construction as the source-level early
           check above (build_cas_key), keyed on the module's per-SCC impl
           hashes instead of the source digest. *)
        let (_, ch) =
          build_cas_key ~target ~target_label ~src_hash:mod_hash in
        Option.iter (fun (k : March_query.Query.Key.t) ->
            k.March_query.Query.Key.tir_hash <- Some (March_cas.Blake3.hash_string mod_hash);
            k.March_query.Query.Key.post_key <- Some ch) !key_capture;
        (* `march query key|why-miss` (A7): both keys are known here, before
           any lookup, emit or link. *)
        (match !query_req, !key_capture with
         | Some r, Some now when March_query.Query.is_cache_query r.March_query.Query.sub ->
           let module Q = March_query.Query in
           let cached k = March_cas.Cas.lookup_artifact store k <> None in
           let source_cached = cached now.Q.Key.source_key in
           let post_cached = cached ch in
           let a = match r.Q.sub with
             | Q.Key -> Q.key_answer now ~source_cached ~post_cached
             | _ ->
               let before = Q.Key.read ~path:(Q.Key.path ~store_root:(Sys.getcwd () ^ "/.march/cas")
                                                ~entry:now.Q.Key.entry ~target:now.Q.Key.target) in
               Q.why_miss_answer ~before ~now ~source_cached ~post_cached in
           exit (Q.print r a)
         | Some r, None when March_query.Query.is_cache_query r.March_query.Query.sub ->
           prerr_endline "march query: no cache key for this build (a report flag disables the cache)";
           exit 2
         | _ -> ());
        let cached_ok =
          (* --emit-llvm and emit-time audits: see [post_tir_cache_bypass]. *)
          match post_tir_cache_bypass () with
          | Some why ->
            if Sys.getenv_opt "MARCH_DEBUG_CASFLAGS" <> None then
              Printf.eprintf "MARCH_CASFLAGS: post-TIR cache bypassed (%s)\n%!" why;
            false
          | None ->
          match March_cas.Cas.lookup_artifact store ch with
          | Some cached_bin ->
            March_cas.Cas.copy_artifact ~src:cached_bin ~dest:out_bin
          | None -> false
        in
        (if cached_ok then begin
          (* A post-TIR hit ran the whole front end, so it knows this
             source's diagnostics and load set: record the source-level
             entry too (artifact, diagnostics, depend-mode key), or every
             later identical build would stop at this same, slower hit. *)
          (match source_cas_state with
           | Some (src_store, src_ch) ->
             March_cas.Cas.store_artifact src_store src_ch out_bin;
             March_cas.Cas.store_diagnostics src_store src_ch
               (Buffer.contents replay_log);
             Option.iter (fun f -> f ~user_files ~artifact:out_bin
                             ~diag:(Buffer.contents replay_log)) !depend_store
           | None -> ());
          Printf.eprintf "compiled %s (cached)\n" out_bin
        end else
          (* Cache miss (or stale artifact / failed copy): emit LLVM IR,
             call clang, then cache the binary.  [let () = … in], not a
             bare [;]: [;] binds looser than if/else, which would leave
             only this assignment in the else branch and run emission +
             clang on every cache hit too. *)
          let () = March_tir.Llvm_toplevel.rc_checks := sanitize_mode () <> None in
          let ir, unit_irs =
            match effective_units target with
            | None ->
              March_tir.Llvm_emit.emit_module ~fast_math:!fast_math ~pmap_threshold:!pmap_threshold ~target ~hot_reload:(hr_config ()) ~impl_hashes:hr_impl_hashes ~remote_impl_hashes:rpc_impl_hashes ~remote_sig_hashes:remote_sig_hashes ~hr_sig_hashes ~emit_main:(not !compile_so) ~cap_attrib ~cap_decls ?cap_manifest
                ~k_table:pipe.March_tir.Contract_pipeline.k_table tir, []
            | Some units ->
              (* The shared unit first; [unit_irs] are the others. *)
              (match March_tir.Llvm_emit.emit_module_units ~units ~fork_map:units_fork_map ~jobs:(units_emit_jobs ()) ?finish:(units_finish target) ~fast_math:!fast_math ~pmap_threshold:!pmap_threshold ~target ~hot_reload:(hr_config ()) ~impl_hashes:hr_impl_hashes ~remote_impl_hashes:rpc_impl_hashes ~remote_sig_hashes:remote_sig_hashes ~hr_sig_hashes ~emit_main:(not !compile_so) ~cap_attrib ~cap_decls ?cap_manifest
                       ~k_table:pipe.March_tir.Contract_pipeline.k_table tir with
               | first :: rest -> first, rest
               | [] -> assert false) in
          let ir = embed_hcr_metadata (hcr_manifest ch) ir in
          let ir = match !shell_ident_decls with
            | Some decls ->
              (* The functions a shell fragment may call instead of copying:
                 this build's, with the signatures it emitted and the
                 parameter modes its Perceus placed RC against. *)
              let is_slot n = match hr_config () with
                | Some cfg -> March_tir.Hot_reload.is_slot_fn cfg n
                | None -> false in
              ir ^ March_jit.Shell_ident.ir_global
                { March_jit.Shell_ident.decls;
                  tags = March_jit.Shell_ident.tags_of_types tir.March_tir.Tir.tm_types;
                  fns = March_jit.Shell_ident.node_fns
                      ~ir:(if unit_irs = [] then ir else String.concat "\n" (ir :: unit_irs))
                      ~is_slot
                      ~modes:March_tir.Clo_flags.borrowed_params }
            | None -> ir in
          let ir = finish_ir target ir in
          let unit_irs =
            if units_finish target <> None then unit_irs
            else List.map (finish_ir target) unit_irs in
          stamp "llvm-emit";
          (* clang reads the per-process temp, never the shared [ll_file]
             another concurrent compile of this source may be rewriting; see
             [ll_tmp] above. *)
          write_ll_tmp ir;
          let unit_lls = write_unit_lls unit_irs in
          if is_wasm then begin
            (* ── WASM compilation path ──────────────────────────────────── *)
            let wasm_runtime = match find_runtime_file "march_runtime_wasm.c" with
              | Some p -> p
              | None ->
                (* Fall back to main runtime with -DMARCH_WASM *)
                (match find_runtime_file "march_runtime.c" with
                 | Some p -> p
                 | None ->
                   Printf.eprintf "march: cannot find runtime for WASM target\n"; exit 1)
            in
            let triple = March_tir.Llvm_emit.target_triple target in
            let opt_flag = Printf.sprintf " -O%d" (effective_opt ()) in
            let clang, target_flags, extra_sources, ffi_links = match target with
              | March_tir.Llvm_emit.Wasm64Wasi | March_tir.Llvm_emit.Wasm32Wasi ->
                let wasi_sdk = match Sys.getenv_opt "WASI_SDK_PATH" with
                  | Some p -> p
                  | None ->
                    if Sys.file_exists "/opt/wasi-sdk" then "/opt/wasi-sdk"
                    else begin
                      Printf.eprintf "march: wasi-sdk not found. Set WASI_SDK_PATH or install to /opt/wasi-sdk\n";
                      exit 1
                    end
                in
                (Filename.concat wasi_sdk "bin/clang",
                 " --sysroot=" ^ Filename.quote (Filename.concat wasi_sdk "share/wasi-sysroot"),
                 [], [])
              | _ ->
                (* Prefer the existing SDK and Homebrew candidates, and support
                   an explicit Clang or a wasm32 toolchain installed on PATH. *)
                let clang =
                  match Sys.getenv_opt "MARCH_WASM_CLANG" with
                  | Some p when p <> "" -> p
                  | _ ->
                    let candidates =
                      Option.to_list (Option.map
                        (fun p -> Filename.concat p "bin/clang") (Sys.getenv_opt "WASI_SDK_PATH"))
                      @ ["/opt/wasi-sdk/bin/clang"; "/opt/homebrew/opt/llvm/bin/clang";
                         "/usr/local/opt/llvm/bin/clang"] in
                    Option.value ~default:"clang" (List.find_opt Sys.file_exists candidates)
                in
                let tracing_flag, heap_sources =
                  if !wasm_tracing_heap then
                    match find_runtime_file "march_wasm_heap.c" with
                    | Some p -> " -DMARCH_WASM_TRACING_HEAP", [p]
                    | None ->
                      prerr_endline "march: cannot find march_wasm_heap.c for --wasm-tracing-heap";
                      exit 1
                  else "", [] in
                let ffi_inc =
                  if !ffi_c_files = [] then ""
                  else " -I" ^ Filename.quote (Filename.dirname wasm_runtime) in
                let flags =
                  " -ffreestanding -nostdlib -Wl,--no-entry"
                  ^ " -Wl,--export-memory -Wl,--fatal-warnings" ^ tracing_flag ^ ffi_inc in
                (clang, flags, heap_sources @ List.rev !ffi_c_files, List.rev !ffi_link_flags)
            in
            let wasm_dbg_flag = if !debug_mode || !debug_tui_mode || !debug_info then " -g" else "" in
            let inputs = String.concat " " (List.map Filename.quote
              (wasm_runtime :: ll_tmp :: extra_sources @ ffi_links)) in
            let cmd = Printf.sprintf
              "%s --target=%s%s%s%s -DMARCH_WASM -Wno-unused-command-line-argument %s -o %s"
              (Filename.quote clang) triple target_flags opt_flag wasm_dbg_flag inputs
              (Filename.quote out_bin) in
            let rc = Sys.command cmd in
            publish_ll ();
            if rc <> 0 then begin
              Printf.eprintf "march: WASM compilation failed (exit %d)\n  cmd: %s\n" rc cmd; exit 1
            end else begin
              stamp "clang";
              March_cas.Cas.store_artifact store ch out_bin;
              (match source_cas_state with
               | Some (src_store, src_ch) ->
                 March_cas.Cas.store_artifact src_store src_ch out_bin;
                 March_cas.Cas.store_diagnostics src_store src_ch
                   (Buffer.contents replay_log);
                 Option.iter (fun f -> f ~user_files ~artifact:out_bin
                                 ~diag:(Buffer.contents replay_log)) !depend_store
               | None -> ());
              Printf.eprintf "compiled %s (%s)\n" out_bin target_label
            end
          end else begin
            (* ── Native compilation path ────────────────────────────────── *)
            (* Before any runtime C is compiled: a program that reaches a codec
               this host (or target) lacks stops here with the package name,
               not at a link error (or, before Stage 3, a run-time Err). *)
            check_codecs_available ~cross:(linux_arch_str (parse_target !target_str) <> None);
            if !static_build then
              Static_link.check_supported ~hot_reload:(!hot_reload_prefix <> None)
                ~compile_so:!compile_so
                ~cross:(linux_arch_str (parse_target !target_str) <> None)
                ~macos:(host_is_darwin ()) ~musl:(Static_link.cc_targets_musl (native_cc ()));
            (* --static: the archives the program needs, resolved now, before
               any runtime C is compiled, so a missing one is the named-package
               error and nothing else. *)
            let static_libs_for r =
              if host_is_darwin () then
                Static_link.macos_link_args ~r ~openssl_flags:(Lazy.force openssl_probe_flags)
                  ~zstd_flags:(Option.value ~default:"" (Lazy.force zstd_probe))
                  ~brotli_flags:(Option.value ~default:"" (Lazy.force brotli_probe))
              else Static_link.musl_link_args ~r in
            let static_reached =
              Static_link.reached (March_tir.Llvm_builtins.called_c_symbols ()) in
            let static_libs_reached =
              if !static_build then static_libs_for static_reached else "" in
            let runtime = match find_runtime_file "march_runtime.c" with
              | Some p -> p
              | None ->
                Printf.eprintf "march: cannot find runtime/march_runtime.c\n"; exit 1
            in
            let opt_flag = Printf.sprintf " -O%d" (effective_opt ()) in
            let runtime_dir = Filename.dirname runtime in
            let http_c      = Filename.concat runtime_dir "march_http.c" in
            let extras_c2   = Filename.concat runtime_dir "march_extras.c" in
            let compress_c2 = Filename.concat runtime_dir "march_compress.c" in
            let blake3_c2 = Filename.concat runtime_dir "march_blake3.c" in
            let blake3_impl_c2 = Filename.concat runtime_dir "third_party/blake3/blake3.c" in
            let blake3_dispatch_c2 = Filename.concat runtime_dir "third_party/blake3/blake3_dispatch.c" in
            let blake3_portable_c2 = Filename.concat runtime_dir "third_party/blake3/blake3_portable.c" in
            let hcr_identity_c2 = Filename.concat runtime_dir "march_hcr_identity.c" in
            let target_hcr_abi = March_tir.Hcr_abi.of_target target in
            let hcr_identity_flags =
              match target_hcr_abi, !hot_reload_prefix with
              | Ok abi, Some prefix ->
                let macro name value =
                  " -D" ^ name ^ "=" ^ Filename.quote ("\"" ^ value ^ "\"") in
                macro "MARCH_HCR_ABI_ID" (March_tir.Hcr_abi.abi_id abi)
                ^ macro "MARCH_HCR_TRIPLE" abi.llvm_triple
                ^ macro "MARCH_HCR_TARGET" abi.canonical_target
                ^ macro "MARCH_HCR_PREFIX" prefix
              | _ -> "" in
            let opt_file2 f = if Sys.file_exists f then Printf.sprintf " %s" f else "" in
            (* One file per optional codec, compiled only when its library
               resolves (cross targets: never); see check_codecs_available. *)
            let codec_c2 =
              let is_cross = linux_arch_str (parse_target !target_str) <> None in
              (if not is_cross && Lazy.force zstd_probe <> None then
                 opt_file2 (Filename.concat runtime_dir "march_compress_zstd.c") else "")
              ^ (if not is_cross && Lazy.force brotli_probe <> None then
                   opt_file2 (Filename.concat runtime_dir "march_compress_brotli.c") else "") in
            let sched_c2  = Filename.concat runtime_dir "march_scheduler.c" in
            let ffi_c2    = Filename.concat runtime_dir "march_ffi.c" in
            let sha1_c2   = Filename.concat runtime_dir "sha1.c" in
            let base64_c2 = Filename.concat runtime_dir "base64.c" in
            (* Runtime-owned C sources, kept separate from the user's own FFI
               shims below: only these are eligible for the precompiled-object
               cache (Stage A, see the runtime_objs binding further down) —
               user shims are per-project and must stay per-invocation. *)
            (* Vendored mimalloc as march_alloc's allocator (see
               runtime/march_alloc.h).  Needs the vendored sources AND the
               shim header staged next to the runtime (a partially staged
               _build/default/runtime silently falls back to libc), a native
               target, and no sanitizer / --compile-so / MARCH_MALLOC=libc
               ([mimalloc_requested]). *)
            let mimalloc_dir = Filename.concat runtime_dir "third_party/mimalloc" in
            let mimalloc_c = Filename.concat mimalloc_dir "src/static.c" in
            let alloc_h = Filename.concat runtime_dir "march_alloc.h" in
            let use_mimalloc =
              mimalloc_requested ()
              && (match parse_target !target_str with
                  | March_tir.Llvm_emit.Native -> true | _ -> false)
              && Sys.file_exists mimalloc_c && Sys.file_exists alloc_h
              && Sys.file_exists (Filename.concat mimalloc_dir "include/mimalloc.h") in
            (* -Dfree=march_free_any -Drealloc=march_realloc_any go into EVERY
               translation unit (runtime, user FFI shims, mimalloc itself,
               which never calls free()/realloc() by those names) so that every
               free()/realloc() routes by provenance; see runtime/march_alloc.h
               for why this is a -D and not a force-included header.
               MI_DEBUG=0: mimalloc defaults to its debug build unless NDEBUG,
               and the runtime's own asserts need NDEBUG unset. *)
            (* MI_TLS_SLOT=89 (macOS only): mimalloc finds the calling thread's
               heap through a TLS variable, and on Darwin every _Thread_local
               access is a call to _tlv_get_addr -- one per mi_malloc, ~10% of
               bench/binary_trees.  With MI_TLS_SLOT it reads the heap pointer
               straight from a reserved pthread TSD slot instead, which is what
               upstream mimalloc does in every macOS build that overrides malloc
               (prim.h, MI_MALLOC_OVERRIDE; slot 89 is libpthread's
               __PTK_FRAMEWORK_OLDGC_KEY9, unused since the Objective-C GC was
               removed).  Linux keeps the TLS variable, which is a
               thread-pointer-relative load there.  See
               specs/progress/2026-10-07-alloc-free-fast-path.md. *)
            let mimalloc_tls_flag =
              if Sys.file_exists "/System/Library/CoreServices"
                 && not (Sys.file_exists "/proc/version")
              then " -DMI_TLS_SLOT=89" else "" in
            let alloc_flags =
              if use_mimalloc then
                Printf.sprintf
                  " -DMARCH_USE_MIMALLOC -DMI_DEBUG=0%s -Dfree=march_free_any -Drealloc=march_realloc_any -I%s -I%s"
                  mimalloc_tls_flag
                  (Filename.quote runtime_dir)
                  (Filename.quote (Filename.concat mimalloc_dir "include"))
              else "" in
            let runtime_extra_c =
              (if use_mimalloc then " " ^ mimalloc_c else "") ^
              (if Sys.file_exists http_c then
                let simd_c    = Filename.concat runtime_dir "march_http_parse_simd.c" in
                let resp_c    = Filename.concat runtime_dir "march_http_response.c" in
                let io_c      = Filename.concat runtime_dir "march_http_io.c" in
                let evloop_c  = Filename.concat runtime_dir "march_http_evloop.c" in
                let udp_c     = Filename.concat runtime_dir "march_udp.c" in
                let tls_c2    = Filename.concat runtime_dir "march_tls.c" in
                Printf.sprintf " %s %s %s%s%s%s%s%s%s%s%s%s" http_c sha1_c2 base64_c2
                  (opt_file2 simd_c) (opt_file2 sched_c2) (opt_file2 resp_c)
                  (opt_file2 io_c) (opt_file2 evloop_c ^ opt_file2 (Filename.concat runtime_dir "march_hpack.c") ^ opt_file2 (Filename.concat runtime_dir "march_h2_frame.c") ^ opt_file2 (Filename.concat runtime_dir "march_h2_conn.c")) (opt_file2 udp_c)
                  (opt_file2 tls_c2 ^ opt_file2 (Filename.concat runtime_dir "march_tls_session.c") ^ opt_file2 (Filename.concat runtime_dir "march_tls_server.c") ^ opt_file2 (Filename.concat runtime_dir "march_https.c") ^ opt_file2 (Filename.concat runtime_dir "march_https_tls.c")) (opt_file2 extras_c2) (opt_file2 compress_c2 ^ codec_c2)
              else
                (* march_extras.c references base64_encode (base64.c) and sha1
                   (sha1.c), so link them whenever extras is linked — independent
                   of the HTTP stack (else an extras-but-no-http build tree fails
                   with undefined _base64_encode / _sha1). opt_file2-guarded. *)
                Printf.sprintf "%s%s%s%s%s" (opt_file2 sched_c2) (opt_file2 extras_c2)
                  (opt_file2 compress_c2 ^ codec_c2) (opt_file2 base64_c2) (opt_file2 sha1_c2))
              ^ (opt_file2 ffi_c2)
              ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_dispatch.c") else "")  (* HCR dispatch table *)
              ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_trace.c") else "")  (* R8 trace sessions *)
              ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_reload.c")    else "")  (* HCR reload server *)
              ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_shell.c")     else "")  (* shell listener: signed EVAL of fragments *)
              ^ (if not !compile_so then
                   opt_file2 blake3_c2 ^ opt_file2 blake3_impl_c2
                   ^ opt_file2 blake3_dispatch_c2 ^ opt_file2 blake3_portable_c2
                 else "")  (* BLAKE3 for server-side cap_root recompute *)
              ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_cap_lattice.c") else "")  (* cap subsumption/normalize for ACTIVATE4 admission *)
              ^ opt_file2 (Filename.concat runtime_dir "march_ctx_escape.c")  (* ~H contextual escapers; referenced by march_extras.c *)
              ^ opt_file2 (Filename.concat runtime_dir "march_handle.c")  (* handle boxes; referenced by march_runtime.c *)
              ^ opt_file2 (Filename.concat runtime_dir "march_file_beneath.c")  (* File.Dir: opens beneath a directory fd *)
              ^ opt_file2 (Filename.concat runtime_dir "tweetnacl.c")  (* ed25519 (ACTIVATE verification) + X25519; core since the node-certificate builtins (march_nacl.c) *)
              ^ opt_file2 (Filename.concat runtime_dir "march_nacl.c") (* ed25519_* / x25519 builtins *)
              ^ opt_file2 (Filename.concat runtime_dir "pqc.c")        (* vendored ML-KEM-768 / ML-DSA-65 (third_party/) *)
              ^ opt_file2 (Filename.concat runtime_dir "march_pqc.c")  (* mlkem768_* / mldsa65_* builtins over pqc.c *)
              ^ (opt_file2 (Filename.concat runtime_dir "march_remote_registry.c"))  (* L4 remote registry *)
              ^ (opt_file2 (Filename.concat runtime_dir "march_monitor_registry.c")) (* dist monitor registry *)
              ^ (opt_file2 (Filename.concat runtime_dir "march_observe.c")) (* observe socket *)
              ^ (opt_file2 (Filename.concat runtime_dir "march_observe_snapshot.c")) (* observe verbs *)
              ^ (opt_file2 (Filename.concat runtime_dir "march_observe_debug.c")) (* signed debug verbs *)
              ^ (opt_file2 (Filename.concat runtime_dir "march_sig.c")) (* deploy-key signatures, nonces, audit log *)
              ^ (opt_file2 (Filename.concat runtime_dir "march_authority.c")) (* the run-time authority's policy (ocap p4) *)
              ^ (if hcr_identity_flags <> "" then opt_file2 hcr_identity_c2 else "")
              ^ (opt_file2 (Filename.concat runtime_dir "march_reclaim.c"))  (* epoch reclamation of dead procs; referenced by march_scheduler.c *)
            in
            (* User FFI shim sources from forge.toml [[ffi]] (--ffi-c). *)
            let user_ffi_c =
              String.concat "" (List.rev_map (fun f -> " " ^ Filename.quote f) !ffi_c_files) in
            let extra_c_files = runtime_extra_c ^ user_ffi_c in
            (* OpenSSL flags for TLS *)
            let openssl_flags2 = Lazy.force openssl_probe_flags in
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
            let compress_flags2 = Lazy.force compress_probe_flags in
            let math_flag = if Sys.unix then " -lm" else "" in
            (* musl needs an explicit -lucontext for the scheduler's green
               threads; glibc has them in libc. See ucontext_link_flags. *)
            let ucontext_flag = ucontext_link_flags () in
            let dbg_flag = if !debug_mode || !debug_tui_mode || !debug_info then " -g" else "" in
            let san_flag = sanitize_clang_flag () in
            (* User FFI linker flags from forge.toml [[ffi]] (--ffi-link), e.g. -lz. *)
            let ffi_link = String.concat "" (List.rev_map (fun f -> " " ^ shell_linker_flag f) !ffi_link_flags) in
            (* When compiling user FFI shims, put the runtime dir on the include
               path so their `#include "march_ffi.h"` resolves with no config. *)
            let ffi_inc = if !ffi_c_files = [] then ""
                          else Printf.sprintf " -I%s" (Filename.quote runtime_dir) in
            (* Target-derived C compiler + linker decisions (cross-compilation).
               [xtarget] is re-parsed locally so nothing here depends on the
               build host: a cross Linux .so/binary needs Linux linker flags even
               when built on macOS, and vice versa. *)
            let xtarget = parse_target !target_str in
            let hcr_abi =
              match March_tir.Hcr_abi.of_target xtarget with
              | Ok abi -> Some abi
              | Error _ -> None
            in
            let link_is_linux =
              match hcr_abi with
              | Some abi -> abi.platform = March_tir.Hcr_abi.Elf
              | None ->
                March_tir.Llvm_emit.target_is_linux xtarget
                || (match xtarget with
                    | March_tir.Llvm_emit.Native -> Sys.file_exists "/proc/version"
                    | _ -> false) in
            let rdynamic_flag =
              (* Export all symbols so dlopen'd patch .so can resolve back to server.
                 Pass via -Wl, so the flag goes straight to the linker, not the clang driver.
                 Linux (GNU ld): --export-dynamic. macOS (ld64): -export_dynamic. *)
              if !hot_reload_prefix <> None && not !compile_so then
                if link_is_linux then " -Wl,--export-dynamic"
                else " -Wl,-export_dynamic"
              else "" in
            let so_flag =
              if !compile_so then
                (* A patch .so carries NO runtime (see patch_inputs below):
                   every march_* symbol it references stays undefined and
                   binds at dlopen time to the host process, whose baseline
                   was linked with -export_dynamic/--export-dynamic above.
                   Linux (GNU ld/lld): a -shared link leaves undefined symbols
                   undefined by default; --allow-shlib-undefined only covers
                   the shared libraries on the link line.  macOS (ld64) needs
                   -undefined dynamic_lookup or the link fails.
                   -Bsymbolic (Linux): the patch's references to its OWN
                   default-visible symbols (the exported boundary functions,
                   e.g. the direct fallback a dispatched call site keeps for
                   the table-not-ready window) bind inside the patch at link
                   time instead of through the global scope, where the
                   baseline's same-named v1 would win.  This replaces the
                   RTLD_DEEPBIND the reload server used to dlopen with, which
                   AddressSanitizer refuses; macOS's two-level namespace
                   binds intra-image references the same way by default. *)
                let undef = if link_is_linux
                            then " -Wl,--allow-shlib-undefined -Wl,-Bsymbolic"
                            else " -undefined dynamic_lookup" in
                " -shared -fPIC" ^ undef
              else "" in
            let reload_ldl =
              (* -ldl is needed on Linux for dlopen; macOS has it in libc. *)
              if !hot_reload_prefix <> None && not !compile_so
                 && link_is_linux then " -ldl" else "" in
            let cap_sandbox_define =
              (* --cap-sandbox: embed a DENY-DEFAULT SBPL profile derived from
                 this module's own inferred capabilities, applied by
                 march_sandbox_install() before any user code runs
                 (the MARCH_CAP_PROFILE block in runtime/march_runtime.c).

                 Defense in depth only: whoever builds the binary chooses
                 whether to compile it in, so a hostile publisher omits it.
                 Its value is a binary you built and trust, deployed where
                 forge is not the launcher (systemd, a supervisor) --- the
                 case `forge cap run` cannot reach.  Externally imposed
                 enforcement stays the stronger mechanism.

                 Baseline mirrors forge/lib/cap_sandbox.ml's sbpl_baseline,
                 minus process-exec (gated on IO.Process below; forge needs it
                 unconditionally for a different reason); the two are kept in
                 step by test/test_cap_sandbox_profile.ml. *)
              if not !cap_sandbox then ""
              else begin
                (* Filter to THIS module's own functions.  Using the whole
                   closure table unions in every linked stdlib function and
                   yields the app-invariant "needs everything" set --- which
                   would grant a pure program network and filesystem write
                   access, i.e. a sandbox that sandboxes nothing.  Same
                   filtering as `march caps`. *)
                let caps = own_caps_of_this_module
          ~stdlib_files:(stdlib_span_files stdlib_decls) typecheck_env desugared in
                let declared_scopes =
                  March_typecheck.Typecheck.declared_cap_scopes typecheck_env in
                let holds klass =
                  List.exists (fun c ->
                      March_caps.Cap_lattice.cap_subsumes klass c
                      || March_caps.Cap_lattice.cap_subsumes c klass) caps
                in
                let b = Buffer.create 512 in
                Buffer.add_string b "(version 1)(deny default)";
                Buffer.add_string b "(allow file-read* file-read-metadata)";
                Buffer.add_string b
                  "(allow file-write-data (literal \\\"/dev/null\\\") \
                   (literal \\\"/dev/stdout\\\") (literal \\\"/dev/stderr\\\") \
                   (literal \\\"/dev/tty\\\"))";
                Buffer.add_string b "(allow sysctl-read)(allow mach*)(allow signal)";
                Buffer.add_string b "(allow ipc-posix-shm)";
                if holds "IO.Gpu" then
                  Printf.bprintf b "(allow iokit-open (iokit-user-client-class \\\"%s\\\"))"
                    March_forge.Cap_sandbox.metal_user_client;
                (* Scoped filesystem grants.
                   WRITE only, and that asymmetry is measured, not assumed:

                   - file-write is not granted by the baseline, so narrowing it
                     to a subpath genuinely enforces.  Verified both ways: an
                     in-scope write succeeds, an out-of-scope one is refused.
                   - file-read IS granted by the baseline, unconditionally,
                     because dyld must map system libraries before any user
                     code exists.  A scoped read allow would therefore be
                     DECORATIVE — it adds nothing to a blanket grant already
                     present.  Narrowing the baseline was tried and aborts the
                     runtime (SIGABRT) even with /usr/lib, /System, /usr/share
                     and /dev/urandom explicitly allowed.  So IO.FileRead stays
                     advisory here rather than shipping a rule that looks like
                     enforcement and is not.  Linux scopes reads properly via
                     the mount-namespace allow-list in forge/lib/cap_sandbox.ml.

                   Symlinks: the kernel matches subpaths AFTER resolving
                   symlinks, while normalization here is lexical (the build
                   machine's filesystem is not the deployment machine's).  A
                   "/tmp/x" subpath baked in here would match nothing on macOS
                   (/tmp -> /private/tmp) and deny every in-scope write.  So
                   the scoped clauses are NOT part of the compile-time profile
                   text: the lexical scopes travel separately as
                   MARCH_CAP_WRITE_SCOPES, and march_sandbox_install()
                   realpath()s each one on the deployment machine (longest
                   existing prefix, rest re-appended) and appends the subpath
                   clauses before sandbox_init. *)
                let write_scopes =
                  List.filter_map (fun (cap, sc) ->
                      if March_caps.Cap_lattice.cap_subsumes "IO.FileWrite" cap
                         || March_caps.Cap_lattice.cap_subsumes cap "IO.FileWrite"
                      then Some sc else None)
                    declared_scopes
                in
                (* C string literals for the scopes, comma-separated, used as
                   an array initializer by the runtime.  Escapes only what C
                   needs (quote, backslash, controls as octal); UTF-8 bytes
                   pass through untouched. *)
                let c_string_lit (str : string) : string =
                  let buf = Buffer.create (String.length str + 2) in
                  Buffer.add_char buf '"';
                  String.iter (fun c ->
                      match c with
                      | '"' -> Buffer.add_string buf "\\\""
                      | '\\' -> Buffer.add_string buf "\\\\"
                      | c when Char.code c < 0x20 || Char.code c = 0x7f ->
                        Buffer.add_string buf (Printf.sprintf "\\%03o" (Char.code c))
                      | c -> Buffer.add_char buf c) str;
                  Buffer.add_char buf '"';
                  Buffer.contents buf
                in
                let scoped_write_lits =
                  if not (holds "IO.FileWrite") then []
                  (* An unscoped grant among them means any path: narrowing
                     would be a lie if one declaration is unrestricted. *)
                  else if write_scopes = []
                       || List.exists (fun sc -> sc = None) write_scopes then begin
                    Buffer.add_string b "(allow file-write*)";
                    []
                  end else
                    List.sort_uniq compare
                      (List.filter_map (Option.map March_caps.Cap_scope.normalize)
                         write_scopes)
                    |> List.map c_string_lit
                in
                (* Network is split by direction, not granted as network*.
                   holds is bidirectional, so a program holding only
                   IO.NetConnect makes holds "IO.Network" true; granting
                   network* on that would hand it network-bind too.  Measured
                   2026-09-28 (macOS 26, arm64) with sandbox-exec and real
                   March binaries:
                   - a NetConnect-only client (tcp_connect by hostname, then
                     Tls.https_get) runs under network-outbound alone.
                     Name resolution needs it too: getaddrinfo talks to
                     mDNSResponder over a unix socket, which is
                     network-outbound, not mach-lookup ((allow mach* ) alone
                     gives "getaddrinfo failed").
                   - a NetListen-only HttpServer runs under network-bind +
                     network-inbound, and fails to bind (EPERM) under
                     network-outbound alone.
                   Holding IO.Network (or IO) makes both true.  forge's
                   profile_for makes the same split. *)
                if holds "IO.NetConnect" then
                  Buffer.add_string b "(allow network-outbound)";
                if holds "IO.NetListen" then
                  Buffer.add_string b "(allow network-bind)(allow network-inbound)";
                (* process-exec is gated with process-fork, NOT baseline.
                   forge's profile_for keeps it unconditional because
                   sandbox-exec must itself exec the target (deny -> exit 71);
                   here the profile is applied from INSIDE the already-running
                   process (march_sandbox_install), so nothing needs to exec
                   it again.  Measured 2026-09-21 (macOS 26, arm64): without
                   process-exec a sandboxed binary starts, spawns threads and
                   allocates normally, and execve() returns EPERM.  This makes
                   IO.Process cover exec on both backends (Linux denies
                   execve/execveat via MARCH_CAP_DENY_EXEC below). *)
                if holds "IO.Process"   then
                  Buffer.add_string b "(allow process-fork)(allow process-exec)";
                (* Per-capability DENY flags, consumed by the Linux
                   seccomp-bpf builder in runtime/march_runtime.c.  Emitted on
                   both platforms so the two backends are driven by one
                   decision rather than two copies of it. *)
                let deny name held =
                  if held then "" else " -DMARCH_CAP_DENY_" ^ name in
                let deny_flags =
                  deny "NET"   (holds "IO.Network")
                  (* holds is bidirectional, so IO.NetConnect alone makes
                     holds "IO.Network" true and clears NET (socket() is
                     needed to connect).  LISTEN is the narrower deny that
                     still stops such a program from binding a listener. *)
                  ^ deny "LISTEN" (holds "IO.NetListen")
                  ^ deny "EXEC"  (holds "IO.Process")
                  ^ deny "WRITE" (holds "IO.FileWrite")
                in
                (* Filename.quote the ALREADY-quoted C literal so the shell
                   hands clang a real string; without the inner quotes the
                   macro expands as bare SBPL tokens and the runtime will not
                   compile. *)
                let scopes_define =
                  if scoped_write_lits = [] then ""
                  else
                    " -DMARCH_CAP_WRITE_SCOPES="
                    ^ Filename.quote (String.concat "," scoped_write_lits)
                in
                " -DMARCH_CAP_PROFILE="
                ^ Filename.quote ("\"" ^ Buffer.contents b ^ "\"")
                ^ scopes_define
                ^ deny_flags
              end in
            let strip_flag =
              (* Capability-by-absence (specs/2026-08-03-forge-cap-audit-design.md
                 §4.1): drop runtime functions the program never references, so a
                 binary physically cannot perform a capability it does not use —
                 and `forge cap inspect` can read capabilities from what remains.

                 Executables only.  A hot-reload .so resolves __march_init and
                 __migrate_<Actor> via dlsym (runtime/march_reload.c:318-351),
                 which the linker cannot see, so stripping would break hot
                 deploy; the --hot-reload server build likewise exports symbols
                 (-Wl,--export-dynamic above) for the dlopen'd patch .so to
                 resolve against. *)
              if !compile_so || !hot_reload_prefix <> None then ""
              else if link_is_linux then " -Wl,--gc-sections"
              else " -Wl,-dead_strip" in
            let section_cflags =
              (* ELF --gc-sections only drops whole sections; without
                 -ffunction-sections each object's .text is one section and
                 individual functions survive (verified with gcc 11 and
                 clang 18 — design §4.1).  Mach-O gets function granularity
                 for free via .subsections_via_symbols.  Runtime_archive.ensure
                 folds cflags into its cache key, so stale non-sectioned
                 runtime objects are invalidated automatically. *)
              (if strip_flag <> "" && link_is_linux
               then " -ffunction-sections -fdata-sections"
               else "")
              (* Allocator flags ride along with the section flags: this
                 binding is spliced into BOTH the cached-runtime-object cflags
                 and the monolithic link command, which is exactly where the
                 allocator selection has to be identical. *)
              ^ alloc_flags in
            (* Cleanup pads (lib/tir/unwind.ml): only a program that has some
               gets the runtime half, and with it a reference to the unwinder.
               clang finds that in libgcc (libgcc_eh under -static) or
               libSystem; zig links its libunwind only when asked. *)
            let unwind_define =
              if !March_tir.Unwind.active then " -DMARCH_UNWIND_PADS=1" else "" in
            let unwind_libs =
              if !March_tir.Unwind.active
                 && March_tir.Llvm_emit.zig_target (parse_target !target_str) <> None
              then " -lunwind" else "" in
            let signing_define =
              if !hot_reload_prefix <> None && not !compile_so && !signing_pubkey <> "" then
                match b64_decode_pubkey !signing_pubkey with
                | Some hex -> Printf.sprintf " -DMARCH_SIGNING_PUBKEY_HEX=\\\"%s\\\"" hex
                | None ->
                  Printf.eprintf "march: --signing-pubkey: invalid base64 or not 32 bytes\n";
                  ""
              else "" in
            (* Target-derived C compiler + arch flags (cross-compilation). *)
            let cc_driver =
              match March_tir.Llvm_emit.zig_target xtarget with
              | Some zt -> Printf.sprintf "zig cc -target %s" zt
              | None    -> native_cc ()
            in
            let arch_cflags =
              (* --target-cpu replaces the baseline ISA flag.  The spelling is
                 per ARCH, not per host: clang rejects -march=<x86 cpu> on
                 arm64 and vice versa, and Native means "this host". *)
              let cpu = !target_cpu in
              let x86 = if cpu <> "" then " -march=" ^ cpu else " -msse4.2" in
              (* -mno-outline: clang's AArch64 machine outliner (on by default
                 for Apple arm64 even at -O2) turned common instruction runs in
                 the runtime's hottest paths -- mimalloc's mi_free above all --
                 into bl/ret round trips through OUTLINED_FUNCTION_n stubs.
                 Turning it off saved ~9% of bench/binary_trees' CPU time on
                 an M3 (specs/progress/2026-10-07-alloc-free-fast-path.md); the
                 price is a few KB of text. *)
              let arm = (if cpu <> "" then " -mcpu=" ^ cpu else "") ^ " -mno-outline" in
              match xtarget with
              | March_tir.Llvm_emit.(LinuxGnu { arch = Arm64; _ }) -> arm   (* NEON by default; SSE flags are x86-only *)
              | March_tir.Llvm_emit.(LinuxGnu { arch = X86_64; _ }) -> x86
              | March_tir.Llvm_emit.Native -> if host_is_arm64 () then arm else x86
              | March_tir.Llvm_emit.(Wasm64Wasi | Wasm32Wasi | Wasm32Unknown | Js) -> ""
            in
            (* Cross Linux link (P3): link TLS (OpenSSL 3) + gzip (zlib) against a
               TARGET sysroot instead of the host's homebrew libs.  march_tls.c
               and march_compress.c cross-compile cleanly given the target
               headers, so KEEP them; but drop march_blake3.c (needs a target
               libblake3 we don't vendor) and march_reload.c (the HCR reload
               server — hot-reload-over-cross is out of scope; its symbols are the
               only thing that pulled in blake3).  Host-discovered link flags are
               replaced wholesale so no -L/opt/homebrew/lib leaks into the cross
               link.  See specs/2026-07-04-cross-compile-linux-hot-deploy-design.md
               §5 (P3). *)
            let is_cross = March_tir.Llvm_emit.target_is_linux xtarget in
            let cross_sysroot =
              if not is_cross || !compile_so then None
              else match linux_arch_str xtarget with
                | None -> None
                | Some arch ->
                  (match cross_sysroot_dir arch with
                   | Some d -> Some d
                   | None ->
                     Printf.eprintf
                       "march: cross-compile target sysroot for linux/%s not found.\n\
                       \  TLS (OpenSSL) + gzip (zlib) cross-linking needs target \
                        libssl/libcrypto/libz + headers.\n\
                       \  Populate the cache with:\n\
                       \      scripts/fetch-cross-sysroot.sh %s\n\
                       \  or point MARCH_CROSS_SYSROOT_%s (or MARCH_CROSS_SYSROOT) \
                        at a prepared sysroot\n\
                       \  (a dir with lib/{libssl.so.3,libcrypto.so.3,libz.so.1} + \
                        include/openssl + include/zlib.h).\n"
                       arch arch (String.uppercase_ascii arch);
                     exit 1)
            in
            (* Direct positional .so paths (NOT -l:/-L): lld can't find the target
               .sos via -l:libssl.so.3, but a direct path links and records the
               correct DT_NEEDED soname.  zstd/brotli stay off for cross (zlib is
               the only mandatory codec; gzip/deflate is pure zlib). *)
            let openssl_flags2 = match cross_sysroot with
              | None -> if !compile_so then "" else openssl_flags2
              | Some sr ->
                Printf.sprintf " -I%s/include %s/lib/libssl.so.3 %s/lib/libcrypto.so.3"
                  sr sr sr
            in
            let compress_flags2 = match cross_sysroot with
              | None -> if !compile_so then "" else compress_flags2
              | Some sr ->
                Printf.sprintf " -I%s/include %s/lib/libz.so.1" sr sr
            in
            (* The vendored portable implementation is used for every target;
               never probe or link a host libblake3 during a cross build. *)
            let blake3_flags2 =
              if Sys.file_exists blake3_c2 then
                " -DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2"
                ^ " -DBLAKE3_NO_AVX512 -DBLAKE3_USE_NEON=0"
              else "" in
            (* A hot-reload patch (--compile-so) links NONE of the runtime and
               none of the user's FFI shims: only its own generated IR plus
               march_hcr_identity.c, the three constant strings the reload
               server reads with dlsym(handle, ...) to preflight the patch's
               target identity (dlsym on a handle does not search the host
               executable, so the patch must carry them itself).

               Before this rule a patch carried a full second copy of the C
               runtime (everything but march_dispatch.c/march_reload.c), so
               code the patch ran used a second scheduler table, a second
               vault registry and every other runtime file-static: the first
               task a new-code handler spawned died with "no green thread
               running on this scheduler", and Vault.whereis from new code
               could not see state the old code created
               (specs/progress/2026-09-25-hcr-patch-so-private-runtime-copy.md).
               Every march_* reference the patch makes is left undefined
               (so_flag above) and binds to the host process at dlopen time:
               the --hot-reload baseline is linked with -export_dynamic /
               --export-dynamic (rdynamic_flag) for exactly that.  User FFI
               shims are in the same position: they are linked (and exported)
               by the baseline, and a second copy in the patch would duplicate
               their state too; a patch that needs a NEW shim fails to dlopen
               with an undefined symbol rather than silently carrying one.
               The cross-compiled patch (--target linux/amd64 or arm64) is the same rule
               with no exceptions left to make. *)
            let patch_inputs =
              if hcr_identity_flags <> "" then String.trim (opt_file2 hcr_identity_c2) else "" in
            (* -fno-strict-aliasing -fwrapv: the C runtime pervasively type-puns
               (tagged pointers, reading a march_value cell's fields as different
               types, int<->ptr casts), which is strict-aliasing UB. Without these
               flags an aggressive -O2 optimizer (notably stock Linux clang, unlike
               Apple/zig clang) miscompiles the FFI Result/Option decoders and reads
               a neighboring constant — e.g. an Err("nan") payload surfaced as
               "bad int". The test-runner C rules already pass these; the production
               --compile path must too. *)
            (* Stage A: reuse precompiled runtime objects when this build's
               flags admit it, so clang only has to compile the (small)
               generated .ll instead of the whole ~20-file C runtime.  See
               lib/cas/runtime_archive.ml for the cache key and why the
               whole-binary CAS above cannot serve this.

               Deliberately narrow eligibility — every excluded case either
               bakes a per-invocation -D into the runtime sources or changes
               how they compile, and none of them is on any CI path (verified
               by grep over test/dune + ci.yml), so the fallback staying on
               today's exact monolithic command costs nothing measurable:
                 - non-Native targets: cross builds swap in a target sysroot
                   and drop sources (see the is_cross filter above); wasm/js
                   never reach here at all;
                 - --compile-so: adds -fPIC to every runtime object;
                 - MARCH_HTTP_EVLOOP=1: -DMARCH_HTTP_USE_EVLOOP is read from
                   march_http.h, so it changes more than march_http_evloop.c.
               A --hot-reload server build is eligible except for
               [per_build_runtime_srcs], the files that read its
               --signing-pubkey and HCR-identity -Ds: those stay sources on
               the final command line, which still carries both -Ds.
               MARCH_NO_RUNTIME_CACHE=1 forces the fallback for A/B checks. *)
            let per_build_runtime_srcs =
              if signing_define = "" && hcr_identity_flags = "" then []
              else [ "march_sig.c"; "march_reload.c"; "march_shell.c"; "march_hcr_identity.c" ] in
            let runtime_objs =
              let eligible =
                (match xtarget with March_tir.Llvm_emit.Native -> true | _ -> false)
                && not !compile_so
                && evloop_flag = ""
                && Sys.getenv_opt "MARCH_NO_RUNTIME_CACHE" = None
              in
              if not eligible then None
              else begin
                let all_srcs =
                  runtime
                  :: (String.split_on_char ' ' runtime_extra_c
                      |> List.filter (fun s -> s <> "")) in
                let per_build src = List.mem (Filename.basename src) per_build_runtime_srcs in
                let srcs = List.filter (fun src -> not (per_build src)) all_srcs in
                (* Byte-identical to the compile half of the command below,
                   minus link-only/user-FFI pieces: -L/-l are inert under -c
                   (and -Wno-unused-command-line-argument is already passed),
                   while the -D/-I inside the openssl/compress/blake3 flags
                   genuinely affect codegen and so must be in the key. *)
                let cflags =
                  (* cap_sandbox_define MUST be here, not only on the link
                     line: these objects are precompiled and cached, so a
                     define applied at link time never reaches
                     the runtime and --cap-sandbox silently becomes a
                     no-op.  Runtime_archive.ensure keys on cflags, so
                     including it also invalidates objects built without it. *)
                  Printf.sprintf
                    "%s%s%s%s%s -Wno-unused-command-line-argument -fno-strict-aliasing -fwrapv%s%s%s%s"
                    (Printf.sprintf " -O%d" (runtime_opt ())) dbg_flag san_flag arch_cflags section_cflags
                    openssl_flags2 compress_flags2 blake3_flags2 (cap_sandbox_define ^ unwind_define) in
                match March_cas.Runtime_archive.ensure ~cc:cc_driver ~cflags ~sources:srcs with
                | Ok objs ->
                  (* Each per-build source back where it sat, between the
                     objects, so the link order is the monolithic one. *)
                  let rec weave srcs objs = match srcs, objs with
                    | src :: srcs, _ when per_build src -> src :: weave srcs objs
                    | _ :: srcs, o :: objs -> o :: weave srcs objs
                    | [], _ | _ :: _, [] -> objs in
                  Some (weave all_srcs objs)
                | Error msg ->
                  (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
                     Printf.eprintf
                       "march: runtime object cache unavailable (%s); \
                        falling back to full recompile\n%!" msg);
                  None
              end
            in
            (* Static-output design Stage 2 (specs/2026-09-23-static-compile-
               output-design.md §5.1): the members that alone need a library
               (march_tls.o: OpenSSL; march_compress.o: zlib/zstd/brotli) go
               into an archive linked AFTER the program's object, so a program
               that never reaches TLS or Compress links neither member and,
               with as-needed, records neither library.  Executables only, with
               the cached objects (runtime_objs' own eligibility: native, no
               --compile-so, no event-loop build), and not a hot-reload
               server ([rdynamic_flag]): that keeps the whole runtime, because a patch
               .so resolves every runtime symbol against it (design D6).
               Every other member stays a loose object; see
               Runtime_archive.ensure_opt_archive for why. *)
            let opt_archive =
              match runtime_objs with
              | Some objs when rdynamic_flag = ""
                            && Sys.getenv_opt "MARCH_NO_RUNTIME_ARCHIVE" = None ->
                let members = List.filter (fun o ->
                    List.mem (Filename.basename o) March_cas.Runtime_archive.archived_members) objs in
                (match March_cas.Runtime_archive.ensure_opt_archive ~objs:members with
                 | Ok a -> Some (members, a)
                 | Error msg ->
                   (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
                      Printf.eprintf "march: runtime archive unavailable (%s); \
                                      linking every member\n%!" msg);
                   None)
              | _ -> None
            in
            (* Objects go exactly where their sources used to sit, in the same
               order; under [opt_archive], minus the archived members. *)
            let runtime_inputs =
              if !compile_so then patch_inputs
              else match runtime_objs with
                | Some objs ->
                  let loose = match opt_archive with
                    | Some (members, _) -> List.filter (fun o -> not (List.mem o members)) objs
                    | None -> objs in
                  String.trim (String.concat "" (List.map (fun o -> " " ^ Filename.quote o) loose))
                  ^ user_ffi_c
                | None      -> runtime ^ extra_c_files
            in
            (* Under [opt_archive] the runtime's libraries follow the archive
               (GNU ld with --as-needed records a library only for symbols
               already undefined when it reaches it), bracketed by
               --as-needed / --no-as-needed so a user's --ffi-link libraries
               keep today's semantics.  ld64's -dead_strip_dylibs is global, so
               it is passed only when there is no --ffi-link. *)
            let static_reach =
              match opt_archive with
              | Some _ -> static_reached
              | None -> Static_link.everything   (* every member is linked loose *)
            in
            let pre_ll_libs, post_ll_libs =
              if !static_build then begin
                (* Only the -I part of the probes: their -L/-l would link the
                   dylibs.  The archives come from Static_link. *)
                let includes flags =
                  String.split_on_char ' ' flags
                  |> List.filter (fun t -> String.length t > 2 && String.sub t 0 2 = "-I")
                  |> List.map (fun t -> " " ^ t) |> String.concat "" in
                let libs =
                  if opt_archive <> None then static_libs_reached
                  else static_libs_for static_reach in
                (includes openssl_flags2 ^ includes compress_flags2,
                 (match opt_archive with Some (_, a) -> " " ^ Filename.quote a | None -> "") ^ libs)
              end else
              match opt_archive with
              | None -> (openssl_flags2 ^ compress_flags2, "")
              | Some (_, a) ->
                let libs = openssl_flags2 ^ compress_flags2 in
                let bracketed =
                  if link_is_linux then " -Wl,--as-needed" ^ libs ^ " -Wl,--no-as-needed"
                  else if !ffi_link_flags = [] then " -Wl,-dead_strip_dylibs" ^ libs
                  else libs in
                ("", " " ^ Filename.quote a ^ bracketed)
            in
            (* [ffi_link] goes AFTER the program's own object ([ll_tmp]).
               GNU ld resolves an archive only against symbols already
               undefined when it reaches it, so an `--ffi-link lib.a` (an
               [ffi.rust] crate) placed before the object that calls into it
               contributed nothing: "undefined reference to `rusty_add'" on
               Linux, while macOS's ld64, which is order-insensitive, linked
               fine.  Measured 2026-09-28, Ubuntu 24.04 arm64. *)
            (* lld for the ordinary native Linux link, when `ld.lld` is on
               PATH: linking forgepm took 0.26-0.28 s with the default linker
               and 0.10 s with lld (warm).  Only the case that was measured:
               a native executable on Linux.  Not macOS (ld64), not a cross
               build (zig cc and the glibc-floor rules in [parse_target]),
               not --static, a sanitizer build, a --hot-reload server or a
               --compile-so patch (their export and undefined-symbol rules
               were not checked under lld).  MARCH_NO_LLD=1 turns it off. *)
            let lld_flag =
              if link_is_linux
                 && (match xtarget with March_tir.Llvm_emit.Native -> true | _ -> false)
                 && not !static_build && san_flag = ""
                 && !hot_reload_prefix = None && not !compile_so
                 && Sys.getenv_opt "MARCH_NO_LLD" = None
                 && Lazy.force ld_lld_on_path
              then " -fuse-ld=lld" else "" in
            (* MARCH_UNITS: each unit is compiled to an object first, with
               the flags the one-unit command compiles the IR under, and the
               objects take the IR file's place on the link line, the shared
               unit first.  A unit that fails to compile fails the build,
               after clang's diagnostics for it. *)
            let program_inputs =
              if unit_lls = [] then Filename.quote ll_tmp
              else begin
                let pairs = List.mapi (fun k ll ->
                    (k, ll, Printf.sprintf "%s.%d.u%d.tmp.o" basename (Unix.getpid ()) k))
                    (ll_tmp :: unit_lls) in
                at_exit (fun () ->
                    List.iter (fun (_, _, o) ->
                        if Sys.file_exists o then (try Sys.remove o with Sys_error _ -> ()))
                      pairs);
                let unit_cmd ll o = Printf.sprintf
                    "%s%s%s%s%s%s -Wno-unused-command-line-argument -fno-strict-aliasing -fwrapv -c %s -o %s"
                    cc_driver opt_flag dbg_flag san_flag arch_cflags section_cflags
                    (Filename.quote ll) (Filename.quote o) in
                (* B3p (experimental): the unit compiles run side by side,
                   [units_jobs] at a time.  Each clang writes to its own log,
                   and the logs are printed in unit order once all have
                   stopped, so the diagnostics read the same whatever order
                   the compiles finished in.  One failure fails the build:
                   no further unit is started, the running ones finish, and
                   every failed unit is named. *)
                let jobs = units_jobs (List.length pairs) in
                let cmds = List.map (fun (k, ll, o) ->
                    let ucmd = unit_cmd ll o in
                    (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
                       Printf.eprintf "MARCH_CC_CMD: %s\n%!" ucmd);
                    let log = Printf.sprintf "%s.%d.u%d.tmp.log" basename (Unix.getpid ()) k in
                    at_exit (fun () ->
                        if Sys.file_exists log then (try Sys.remove log with Sys_error _ -> ()));
                    (k, ucmd, log)) pairs in
                let results = run_unit_compiles ~jobs cmds in
                List.iter (fun (_, _, log) ->
                    (try
                       let ic = open_in_bin log in
                       let text = really_input_string ic (in_channel_length ic) in
                       close_in ic;
                       prerr_string text
                     with Sys_error _ -> ())) cmds;
                let failed = List.filter (fun (_, rc) -> rc <> Some 0) results in
                if failed <> [] then begin
                  List.iter (fun (k, rc) ->
                      match rc with
                      | Some rc ->
                        Printf.eprintf "march: clang failed (exit %d) on unit %d of %d\n"
                          rc k (List.length pairs)
                      | None -> ()) failed;
                  flush stderr;
                  exit 1
                end;
                stamp "clang-units";
                String.concat " " (List.map (fun (_, _, o) -> Filename.quote o) pairs)
              end in
            let cmd = Printf.sprintf
              "%s%s%s%s%s%s%s%s -Wno-unused-command-line-argument -fno-strict-aliasing -fwrapv%s%s%s%s%s %s%s%s %s%s%s -o %s%s%s%s%s%s"
              cc_driver opt_flag dbg_flag san_flag rdynamic_flag so_flag arch_cflags section_cflags evloop_flag ffi_inc signing_define (cap_sandbox_define ^ unwind_define) hcr_identity_flags runtime_inputs pre_ll_libs blake3_flags2
              program_inputs (post_ll_libs ^ unwind_libs) ffi_link (Filename.quote out_bin)
              math_flag ucontext_flag reload_ldl strip_flag lld_flag in
            (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
               Printf.eprintf "MARCH_CC_CMD: %s\n%!" cmd);
            let rc = Sys.command cmd in
            publish_ll ();
            if rc <> 0 then begin
              Printf.eprintf "march: clang failed (exit %d)\n" rc; exit 1
            end else begin
              (* --static: the binary must prove it, before it is cached. *)
              if !static_build then begin
                Static_link.verify ~macos:(host_is_darwin ()) out_bin;
                Static_link.openssl_notice static_reach
              end;
              stamp "clang";
              March_cas.Cas.store_artifact store ch out_bin;
              (match source_cas_state with
               | Some (src_store, src_ch) ->
                 March_cas.Cas.store_artifact src_store src_ch out_bin;
                 March_cas.Cas.store_diagnostics src_store src_ch
                   (Buffer.contents replay_log);
                 Option.iter (fun f -> f ~user_files ~artifact:out_bin
                                 ~diag:(Buffer.contents replay_log)) !depend_store
               | None -> ());
              Printf.eprintf "compiled %s\n" out_bin
            end
          end);
        (* When building a hot-reload .so, write a sidecar manifest so that
           forge deploy hot knows each function's impl_hash and sig_hash
           without having to dlopen the artifact.  Format:
             # march-hcr-manifest v1
             # cas_hash <64-char blake3 hex>
             <fn_name> <impl_hash> <sig_hash> [callers:<a>,<b>] caps=<sorted-csv>
           (v2 adds `# target`, `# hcr_abi`, `# module_prefix`,
           `# stdlib_hash <digest of the stdlib source compiled against>`
           and `# slots <a>,<b>` (the patch's dispatch slots) header lines.)
           sig_hash may be empty if the function was not hashed.  Under
           --hot-reload it is the slot ABI hash (type signature + parameter
           borrow modes, [hr_abi_sigs]), and the line carries
           `tsig=<type-only hash> modes=<b|o per parameter>` just before
           `caps=` (2026-10-13; `caps=` stays last: scripts match it at the
           end of the line).
           callers: lists other boundary functions that call this one (omitted
           when empty).  The deploy tool uses this to verify that all callers
           of a sig-changed function are also being updated.
           caps: (Phase5C-A.3, revised 2026-07-04 for granularity) the
           function's OWN normalized, sorted inferred IO-capability closure
           from March_typecheck.Typecheck.fn_own_capability_closures — always
           present, empty when the function needs no capabilities.  This is
           deliberately the per-function OWN projection, not the module-merged
           closure: the whole-artifact union is dominated by the linked
           stdlib and is app-invariant, which made the deploy capability gate
           unable to discriminate between artifacts.  There is no
           artifact-wide ROOT cap_root line any more; cap_root is computed
           per-function downstream by the deploy tool from that function's
           own caps= field.
           ROLE <Proto.Role> caps=<sorted-csv> [via=<cap>:<frame>>...;...]
           (distributed-deploys build step 10) follows the function lines:
           one per role with a `role R needs ...` grant, its FULL capability
           closure (everything the role's code reaches), normalized and
           sorted, from March_typecheck.Typecheck.role_capability_closures.
           forge's per-role widening gate compares it with the baseline, and
           ACTIVATE6 signs a root over it for the server's admission gate. *)
        (if !compile_so || !hot_reload_prefix <> None then begin
          let write_sidecar suffix contents =
            let oc = open_out (out_bin ^ suffix) in
            Fun.protect ~finally:(fun () -> close_out oc)
              (fun () -> output_string oc contents) in
          write_sidecar ".hcr_manifest" (hcr_manifest ch);
          write_sidecar ".schemas.json" hcr_schemas
        end);
        (* Phase 5: emit .schemas.json sidecar for actor state schema checking
           at deploy time.  Each entry records the actor's state field names
           and types so forge deploy hot can diff old vs new schemas. *)
        (* Cache the sidecars just written with the artifact, under both
           keys, so the source-level early hit can restore them. *)
        if !compile_so || !hot_reload_prefix <> None then
          List.iter (fun (st, key) -> March_cas.Cas.store_sidecars st key out_bin)
            ((store, ch) :: (match source_cas_state with Some p -> [ p ] | None -> []))
      end (* else begin: non-JS LLVM/clang path *)
      end else begin
        (* --emit-llvm only: write IR and exit *)
        (* Mirror the compile path's per-fn impl_hash map so --emit-llvm
           --hot-reload also publishes real baseline hashes (only built/used
           when --hot-reload is active). *)
        let hr_impl_hashes : (string, string) Hashtbl.t = Hashtbl.create 16 in
        let remote_sig_hashes2 : (string, string) Hashtbl.t = Hashtbl.create 16 in
        let h_sccs = March_cas.Pipeline.hash_module tir in
        if !dump_impl_hashes then write_impl_hashes basename h_sccs;
        (* Non-transitive reload-identity hash — see the compile path above for
           why HCR slots must NOT use the transitive Merkle root. *)
        (let add_hdef (hd : March_cas.Cas.hashed_def) =
           match hd.March_cas.Cas.hd_def with
           | March_cas.Cas.FnDef fd ->
             let h = March_cas.Hash.hash_fn_def fd in
             Hashtbl.replace hr_impl_hashes fd.March_tir.Tir.fn_name
               h.March_cas.Hash.impl_hash;
             Hashtbl.replace remote_sig_hashes2 fd.March_tir.Tir.fn_name
               h.March_cas.Hash.sig_hash
           | March_cas.Cas.TypeDef _ -> ()
         in
         List.iter (function
           | March_cas.Pipeline.HSingle { hs_hdef } -> add_hdef hs_hdef
           | March_cas.Pipeline.HGroup { hg_hdefs; _ } -> List.iter add_hdef hg_hdefs)
           h_sccs);
        let () =
          let stub_suffix = "__rpc_stub" in
          let slen = String.length stub_suffix in
          let pre_fns = pre_opt_tir.March_tir.Tir.tm_fns in
          let pre_fn_tbl = Hashtbl.create 16 in
          List.iter (fun fd -> Hashtbl.replace pre_fn_tbl fd.March_tir.Tir.fn_name fd) pre_fns;
          List.iter (fun (fn : March_tir.Tir.fn_def) ->
            let n = fn.March_tir.Tir.fn_name in
            let nl = String.length n in
            if nl > slen && String.sub n (nl - slen) slen = stub_suffix then begin
              let base = String.sub n 0 (nl - slen) in
              if not (Hashtbl.mem hr_impl_hashes base) then
                match Hashtbl.find_opt pre_fn_tbl base with
                | Some base_fn ->
                  let h = March_cas.Hash.hash_fn_def base_fn in
                  Hashtbl.replace hr_impl_hashes base h.March_cas.Hash.impl_hash;
                  Hashtbl.replace remote_sig_hashes2 base h.March_cas.Hash.sig_hash
                | None -> ()
            end
          ) pre_fns;
          List.iter (fun (fn : March_tir.Tir.fn_def) ->
            let n = fn.March_tir.Tir.fn_name in
            if not (Hashtbl.mem hr_impl_hashes n) then begin
              let h = March_cas.Hash.hash_fn_def fn in
              Hashtbl.replace hr_impl_hashes n h.March_cas.Hash.impl_hash;
              Hashtbl.replace remote_sig_hashes2 n h.March_cas.Hash.sig_hash
            end
          ) pre_fns
        in
        (match hr_config () with
         | None -> ()
         | Some cfg -> hr_slot_hashes ~cfg ~pre_opt:pre_opt_tir tir hr_impl_hashes);
        let hr_type_sigs = hr_canon_type_sigs ~pre_opt:pre_opt_tir tir remote_sig_hashes2 in
        let hr_abi = hr_abi_sigs ~tir ~borrow_map:pipe.March_tir.Contract_pipeline.borrow_map
                          hr_type_sigs in
        hr_sync_work_sigs ~from:hr_type_sigs remote_sig_hashes2;
        let hr_sig_hashes = hr_sig_table hr_abi in
        let hcr_manifest = make_hcr_manifest hr_impl_hashes hr_abi hr_type_sigs in
        March_tir.Llvm_toplevel.rc_checks := sanitize_mode () <> None;
        let ir, unit_irs =
          match effective_units target with
          | None ->
            March_tir.Llvm_emit.emit_module ~fast_math:!fast_math ~pmap_threshold:!pmap_threshold ~target ~hot_reload:(hr_config ()) ~impl_hashes:hr_impl_hashes ~remote_impl_hashes:rpc_impl_hashes ~remote_sig_hashes:remote_sig_hashes2 ~hr_sig_hashes ~emit_main:(not !compile_so) ~cap_attrib ~cap_decls ?cap_manifest
              ~k_table:pipe.March_tir.Contract_pipeline.k_table tir, []
          | Some units ->
            (match March_tir.Llvm_emit.emit_module_units ~units ~fork_map:units_fork_map ~jobs:(units_emit_jobs ()) ?finish:(units_finish target) ~fast_math:!fast_math ~pmap_threshold:!pmap_threshold ~target ~hot_reload:(hr_config ()) ~impl_hashes:hr_impl_hashes ~remote_impl_hashes:rpc_impl_hashes ~remote_sig_hashes:remote_sig_hashes2 ~hr_sig_hashes ~emit_main:(not !compile_so) ~cap_attrib ~cap_decls ?cap_manifest
                     ~k_table:pipe.March_tir.Contract_pipeline.k_table tir with
             | first :: rest -> first, rest
             | [] -> assert false) in
        let ir = embed_hcr_metadata (hcr_manifest "") ir in
          let ir = finish_ir target ir in
        (* Same temp-then-rename as --compile, so a concurrent reader never
           sees a half-written file. *)
        write_ll_tmp ir;
        (* MARCH_UNITS: the other units go beside it as <basename>.u<k>.ll
           (renamed from their temps at exit). *)
        ignore (write_unit_lls
                  (if units_finish target <> None then unit_irs
                   else List.map (finish_ir target) unit_irs));
        publish_ll ();
        Printf.eprintf "wrote %s\n" ll_file
      end
    end
   with
   | March_errors.Errors.ParseError _ as exn -> raise exn
   | March_tir.Js_emit.Js_emit_error _ as exn -> raise exn
   | March_tir.Tir_verify.Failed (stage, findings) ->
     (* Check 4 runs at emission (llvm-emit), after the TIR pipeline's own
        handler; a finding is a compiler bug, as for the earlier checks. *)
     prerr_endline (March_tir.Tir_verify.render ~stage findings);
     exit 3
   | March_tir.Llvm_calls.Ambiguous_iface_call msg ->
     (* A user-program error (an interface-method call whose dispatch
        position is not concrete at the call site — e.g. bare `from_json`
        with several `derive Json` in scope), not a compiler bug: render it
        as an ordinary diagnostic and exit 1, distinct from the
        internal-compiler-error path below (exit 3). *)
     Printf.eprintf "error: %s\n%!" msg;
     exit 1
   | March_tir.Llvm_calls.Unknown_callee msg ->
     (* A direct call to a name that is neither in scope nor a runtime
        builtin.  Formerly a silent `declare` and a link failure; now a
        diagnostic (exit 1) naming the callee and its enclosing function. *)
     Printf.eprintf "error: %s\n%!" msg;
     exit 1
   | exn ->
     (* Every diagnosed failure in this pipeline (parse errors, typecheck
        errors, user-file capability-policy violations, clang/link failures)
        already prints its own message and calls `exit` directly — `exit`
        terminates the process without raising, so it never reaches this
        handler.  Anything that DOES land here is an OCaml exception that
        escaped the compile pipeline (Lower -> Mono -> Perceus -> Opt ->
        Llvm_emit) uncaught: per the Oracle Task 2 survey, every failwith/
        assert-false site in lib/tir is an internal-invariant check, so this
        is always a compiler bug, never a "this construct isn't supported"
        signal.  Render it like a diagnostic instead of letting OCaml print
        a raw "Fatal error: exception ..." with no span and no guidance, and
        exit with a distinct, documented code so tooling (the differential
        oracle) can tell "the compiler crashed" apart from a clean, graceful
        nonzero exit. *)
     let bt = Printexc.get_backtrace () in
     Printf.eprintf "march: internal compiler error: %s\n" (Printexc.to_string exn);
     if bt <> "" then Printf.eprintf "%s" bt;
     Printf.eprintf
       "This is a compiler bug, not a problem with your program. Please file \
        an issue with a minimal reproduction.\n%!";
     exit internal_compiler_error_exit_code
  end
  else if jit_run then begin
    (* Whole-program JIT.  Reuses the REPL's machinery wholesale: the same
       runtime .so, the same cached stdlib prelude .so, and the same
       [get_stdlib_tc_env] seed environment the typecheck above ran against —
       so [run_program]'s internal re-check of the user module is the exact
       check_module_full call made at the top of this function, just re-run to
       produce the type_map that lowering needs. *)
    let runtime_so = ensure_runtime_so () in
    (* Build the --ffi-c / --ffi-link shim .so, as the interpreter and the
       REPL do: without it ffi_shim_so stayed None (only an explicit --ffi-so
       set it) and a program's extern symbols were never loaded. *)
    setup_interpreter_ffi ();
    let jit_ctx = March_jit.Repl_jit.create ~runtime_so
      ~extra_libs:(Option.to_list !March_eval.Eval.ffi_shim_so) () in
    (try
       Fun.protect
         ~finally:(fun () -> March_jit.Repl_jit.cleanup jit_ctx)
         (fun () ->
            (* A test build's JIT stdlib carries the dispatch wrappers (its
               own prelude cache entry: the content hash covers them), and
               [Repl_jit] routes the operations through them. *)
            let prelude_decls =
              if cap_mocking () then stdlib_decls @ cap_dispatch_decls () else stdlib_decls in
            March_repl.Repl.maybe_precompile_stdlib (Some jit_ctx)
              ~stdlib_decls:prelude_decls ~type_map;
            let tc_env = get_stdlib_tc_env ~for_js:false stdlib_decls in
            (* JIT'd code writes through the C runtime's own stdout and can
               terminate the process with C `exit()` (panic_, exit_, a fatal
               signal), which never runs OCaml's at_exit — so anything still
               sitting in OCaml's stdout/stderr buffers, INCLUDING every
               warning and hint printed by the diagnostics pass above, is lost.
               Measured: a two-warning program printed both warnings
               interpreted and neither under --jit.  Drain the host buffers
               here so --jit output is byte-identical to interpreted. *)
            flush stdout;
            flush stderr;
            March_jit.Repl_jit.run_program jit_ctx ~tc_env user_only_desugared)
     with Failure msg ->
       (* A JIT failure is a compiler-side limitation, not a bug in the user's
          program: report it as one clean line.  Without this the user gets
          `Fatal error: exception Failure(...)` plus an OCaml backtrace and
          rc=2, which reads like an internal compiler error. *)
       Printf.eprintf "march --jit: %s\n%!" msg;
       exit 1
     | March_errors.Errors.Diagnostic_exn d ->
       (* A positioned rejection raised while lowering (an interpreter-only
          builtin such as App.stop): the program was refused, correctly, so
          render it as `--compile` does and exit 1.  It used to fall into the
          arm below and be reported as a compiler bug with exit 3. *)
       emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d));
       exit 1
     | exn ->
       (* Same reasoning as the compile_mode `| exn ->` handler above: any
          OCaml exception other than `Failure` that escapes the shared
          Lower -> Mono -> Perceus -> Llvm_emit pipeline (reused wholesale
          here by run_program) is, per the Oracle Task 2 survey, always a
          compiler bug and never a "this construct isn't supported"
          signal. Render it like a diagnostic instead of letting OCaml
          print a raw "Fatal error: exception ..." with no span and no
          guidance, and exit with the same distinct, documented code. *)
       let bt = Printexc.get_backtrace () in
       Printf.eprintf "march: internal compiler error: %s\n" (Printexc.to_string exn);
       if bt <> "" then Printf.eprintf "%s" bt;
       Printf.eprintf
         "This is a compiler bug, not a problem with your program. Please file \
          an issue with a minimal reproduction.\n%!";
       exit internal_compiler_error_exit_code)
  end
  else begin
    (* Set up the on-demand module loader so qualified access like Map.get()
       can trigger loading a stdlib module even if it wasn't explicitly imported.
       This is mostly a fallback — load_stdlib() already loads common modules,
       but this covers modules not in the hardcoded list or REPL scenarios. *)
    March_eval.Eval.module_loader := Some (fun mod_name ->
      match March_modules.Module_registry.find_stdlib_file mod_name with
      | None -> ()
      | Some path ->
        let decls = load_stdlib_file path in
        March_eval.Eval.eval_stdlib_decls decls
    );
    (if !debug_mode || !debug_tui_mode then begin
      let ctx = March_debug.Debug.make_debug_ctx
        ~on_dbg:(fun env ->
          March_debug.Debug_repl.run_session
            (Option.get !March_eval.Eval.debug_ctx) env)
      in
      March_debug.Debug.install ctx;
      Printf.eprintf "[debug] Trace recording enabled (buffer: %d frames)\n%!"
        ctx.March_eval.Eval.dc_trace.March_eval.Eval.rb_cap
    end);
    let print_march_backtrace () =
      let all = March_eval.Eval.get_march_stack () in
      let show_full = Sys.getenv_opt "MARCH_BACKTRACE" = Some "full" in
      (* Canonical stdlib prefix from the same resolver that load_stdlib uses.
         When it matches, no false positives.  When it doesn't match (e.g. the
         stdlib AST was cached from a different build dir), fall back to checking
         that the immediate parent directory is literally named "stdlib" — correct
         for all stdlib paths, both relative and absolute. *)
      let stdlib_prefix_opt =
        match find_stdlib_dir () with
        | None -> None
        | Some p -> Some (p ^ "/")
      in
      let is_stdlib path =
        (match stdlib_prefix_opt with
         | Some prefix when String.starts_with ~prefix path -> true
         | _ -> false)
        || Filename.basename (Filename.dirname path) = "stdlib"
      in
      (* Desugarer-generated EApp nodes use dummy_span (file="<none>", line=0). *)
      let non_synthetic = List.filter (fun f ->
        f.March_eval.Eval.mf_file <> "<none>" && f.March_eval.Eval.mf_line > 0) all
      in
      let frames =
        if show_full then non_synthetic
        else List.filter (fun f -> not (is_stdlib f.March_eval.Eval.mf_file)) non_synthetic
      in
      (* Add "()" to plain identifiers so "panic  file:3" reads as a call site,
         not a definition site.  Operators and <anon> are left as-is. *)
      let display_name name =
        if name = "" || name.[0] = '<' then name
        else
          let is_op_char = function
            | '+' | '-' | '*' | '/' | '=' | '<' | '>' | '!'
            | '&' | '|' | '^' | '~' | '%' -> true
            | _ -> false
          in
          if String.for_all is_op_char name then name
          else name ^ "()"
      in
      if frames <> [] then begin
        Printf.eprintf "\nStack trace (most recent call first):\n";
        List.iteri (fun i f ->
          Printf.eprintf "  [%d] %-24s %s:%d\n"
            i (display_name f.March_eval.Eval.mf_name)
            f.March_eval.Eval.mf_file
            f.March_eval.Eval.mf_line
        ) frames;
        if not show_full then
          Printf.eprintf "\nnote: set MARCH_BACKTRACE=full for all frames including stdlib\n"
      end
    in
    (* A run-time failure in the compile-error style: what happened, the
       source line with a caret, then the chain of calls that led there as
       labelled excerpts.  [frames] is most recent first; each frame's span
       is a call expression (frame 0's is the failing call itself).  Falls
       back to [fallback] when no frame points into a file to show.
       MARCH_BACKTRACE=full shows the standard library's frames too. *)
    let report_runtime_failure ~code ~headline ?(notes = []) ~fallback
        (all : March_eval.Eval.march_frame list) =
      let show_full = Sys.getenv_opt "MARCH_BACKTRACE" = Some "full" in
      let is_stdlib path =
        (match find_stdlib_dir () with
         | Some p when String.starts_with ~prefix:(p ^ "/") path -> true
         | _ -> false)
        || Filename.basename (Filename.dirname path) = "stdlib" in
      let real = List.filter (fun f ->
          f.March_eval.Eval.mf_file <> "<none>" && f.March_eval.Eval.mf_line > 0) all in
      let frames = if show_full then real
        else List.filter (fun f -> not (is_stdlib f.March_eval.Eval.mf_file)) real in
      match frames with
      | [] -> fallback ()
      | top :: callers ->
        let max_callers = 8 in
        let rec take n = function
          | x :: rest when n > 0 -> x :: take (n - 1) rest | _ -> [] in
        let shown = take max_callers callers in
        (* Each caller frame's span is a call expression and its name the
           function called, so the labels read outward from the failure. *)
        let labels = List.map (fun (f : March_eval.Eval.march_frame) ->
            { March_errors.Errors.lbl_span = f.March_eval.Eval.mf_span;
              lbl_message = Printf.sprintf "`%s` was called here" f.March_eval.Eval.mf_name })
            shown in
        let more = List.length callers - List.length shown in
        (* The prelude's `panic` / `todo` wrappers are the failure's own
           machinery, not calls worth pointing a reader at. *)
        let hidden = List.length (List.filter (fun (f : March_eval.Eval.march_frame) ->
            Filename.basename f.March_eval.Eval.mf_file <> "prelude.march") real)
                     - List.length frames in
        let notes = notes
          @ (if more > 0 then
               [ Printf.sprintf "%d more call%s not shown." more (if more = 1 then "" else "s") ]
             else [])
          @ (if hidden > 0 && not show_full then
               [ "Calls inside the standard library are left out; set MARCH_BACKTRACE=full to see them." ]
             else []) in
        let d = { March_errors.Errors.severity = March_errors.Errors.Error;
                  span = top.March_eval.Eval.mf_span; message = headline;
                  labels; notes; code; fix = None } in
        emit_diag_text (Printf.sprintf "%s\n\n\n" (render_user_diag ~src ~filename ~read_file d))
    in
    let strip prefix s =
      if String.starts_with ~prefix s
      then Some (String.sub s (String.length prefix) (String.length s - String.length prefix))
      else None in
    (* The headline and code for an interpreter failure message. *)
    let classify msg =
      match strip "panic: " msg, strip "todo: " msg, strip "unreachable: " msg with
      | Some m, _, _ -> (March_errors.Code.panic, "The program panicked: " ^ m)
      | _, Some m, _ -> (March_errors.Code.panic, "The program reached a `todo`: " ^ m)
      | _, _, Some m -> (March_errors.Code.panic, "The program reached code marked `unreachable`: " ^ m)
      | _ -> (March_errors.Code.runtime_error, "The program stopped with a run-time error: " ^ msg) in
    March_eval.Eval.actor_crash_hook := (fun ~actor ~tag ~args ~state ~frames exn ->
        let msg = match exn with
          | March_eval.Eval.Eval_error m -> m
          | March_eval.Eval.Match_failure m -> "no pattern matched: " ^ m
          | March_eval.Eval.Assert_failure m -> m
          | e -> Printexc.to_string e in
        let reason = match strip "panic: " msg with Some m -> m | None -> msg in
        let show v = March_eval.Eval.value_to_string_pretty ~width:100 v in
        let message = if args = [] then tag
          else Printf.sprintf "%s(%s)" tag (String.concat ", " (List.map show args)) in
        let headline = Printf.sprintf
            "Actor `%s` crashed while handling `%s`: %s" actor message reason in
        let notes = [
          Printf.sprintf "Its state when it crashed: %s" (show state);
          Printf.sprintf "Nothing supervises this `%s`, so it stays dead and later messages \
                          to it are dropped. The rest of the program keeps running." actor ] in
        report_runtime_failure ~code:March_errors.Code.actor_crashed ~headline ~notes
          ~fallback:(fun () -> Printf.eprintf "%s\n%s\n%!" headline (String.concat "\n" notes))
          frames);
    March_eval.Eval.clear_march_stack ();
    setup_interpreter_ffi ();
    (* Actor message identity: the interpreter tags an actor message by its
       checked type, so dispatch drops another actor's (or a variant's)
       same-named message as compiled code does. *)
    March_eval.Eval.ctor_type_of_span := (fun sp ->
        match Hashtbl.find_opt type_map sp with
        | Some t ->
          (match March_typecheck.Typecheck.repr t with
           | March_typecheck.Typecheck.TCon (n, _) -> Some n
           | _ -> None)
        | None -> None);
    March_eval.Eval.typed_messages := true;
    if Capture_oracle.active () then Capture_oracle.install typecheck_env desugared.March_ast.Ast.mod_decls;
    (try
       (try March_eval.Eval.run_module desugared
        with
        | (March_eval.Eval.Eval_error _ | March_eval.Eval.Match_failure _
          | March_eval.Eval.Assert_failure _) as e ->
          (* Diagnostics crash observers see an unhandled panic before the
             process reports it and exits, as compiled (march_panic). *)
          March_eval.Eval.diag_report_crash ~kind:0 ~pid:(-1)
            ~supervised:false ~outer:"main" e;
          raise e)
     with
     | March_eval.Eval.Eval_error msg ->
       (* panic_/todo_/unreachable_ builtins already prefix their messages with
          "panic: " / "todo: " / "unreachable: " — print as-is. *)
       let hint = March_eval.Eval.interface_method_hint desugared msg in
       let code, headline = classify msg in
       report_runtime_failure ~code ~headline
         ~notes:(match hint with Some h -> [ String.trim h ] | None -> [])
         ~fallback:(fun () ->
             Printf.eprintf "%s%s\n" msg (Option.value hint ~default:"");
             print_march_backtrace ())
         (March_eval.Eval.get_march_stack ());
       exit 1
     | March_eval.Eval.Match_failure msg ->
       (* A panic compiled too ("non-exhaustive pattern match"). *)
       report_runtime_failure ~code:March_errors.Code.panic
         ~headline:("The program panicked: no pattern of this `match` matched. " ^ msg)
         ~fallback:(fun () ->
             Printf.eprintf "panic: match failure — %s\n" msg;
             print_march_backtrace ())
         (March_eval.Eval.get_march_stack ());
       exit 1
     | March_eval.Eval.Assert_failure msg when String.starts_with ~prefix:"-- " msg ->
       (* A failed `assert` carries its own rendered report (the line, the
          operands; lib/errors/test_report.ml): print it as it is, then the
          calls that led there. *)
       Printf.eprintf "%s\n" msg;
       let show_full = Sys.getenv_opt "MARCH_BACKTRACE" = Some "full" in
       let calls = List.filter (fun (f : March_eval.Eval.march_frame) ->
           f.March_eval.Eval.mf_file <> "<none>" && f.March_eval.Eval.mf_line > 0
           && (show_full
               || Filename.basename (Filename.dirname f.March_eval.Eval.mf_file) <> "stdlib"))
           (March_eval.Eval.get_march_stack ()) in
       if calls <> [] then begin
         Printf.eprintf "\n    It was reached through these calls, innermost first:\n\n";
         List.iteri (fun i (f : March_eval.Eval.march_frame) ->
             if i < 8 then
               Printf.eprintf "    `%s` was called at %s:%d\n" f.March_eval.Eval.mf_name
                 f.March_eval.Eval.mf_file f.March_eval.Eval.mf_line) calls
       end;
       Printf.eprintf "\n%!";
       exit 1
     | March_eval.Eval.Assert_failure msg ->
       report_runtime_failure ~code:March_errors.Code.panic
         ~headline:("An assertion failed: " ^ msg)
         ~fallback:(fun () ->
             Printf.eprintf "panic: %s\n" msg;
             print_march_backtrace ())
         (March_eval.Eval.get_march_stack ());
       exit 1
     | Unix.Unix_error (Unix.EINTR, syscall, _) ->
       (* SIGINT interrupted a blocking syscall (accept/select/recv) —
          print nothing if shutdown was requested, otherwise show the call *)
       if not !March_eval.Eval.shutdown_requested then
         Printf.eprintf "%s: interrupted syscall: %s\n" filename syscall;
       exit 0);
    March_debug.Debug.uninstall ()
  end

(** Type-check multiple .march files together.
    Parses each file, collects all their declarations, and type-checks the
    combined module.  Exits 0 on success, 1 if any errors are found.
    Used by [forge build] for library projects. *)
(* [run_check_cmd ~emit_caps files] — `march check`, and with [emit_caps] also
   `march caps`: the PACKAGE's inferred capability set as JSON.

   Package-level, not per-file, because per-file analysis does not work: most
   files in a real package reference sibling modules and fail standalone
   (measured: conduit 9/43, depot 14/32, forgepm 15/60), and a union over
   whatever happened to typecheck UNDER-reports — the dangerous direction for
   a capability record, since it certifies a package as needing less than it
   does.  This path loads the whole package exactly as `march check` does, so
   sibling and dependency imports resolve.

   Errors are fatal even in caps mode: a package that does not typecheck has
   no knowable capability set, and reporting a partial one would be the same
   under-report by another route. *)
let caps_env : March_typecheck.Typecheck.env option ref = ref None
(* file path -> module names that file declares.  Used to keep the reported
   capability set to the package's OWN modules. *)
let file_modules : (string, string list) Hashtbl.t = Hashtbl.create 32

let run_check_cmd ?(emit_caps = false) files =
  if files = [] then begin
    Printf.eprintf "march check: no files specified\n"; exit 1
  end;
  let stdlib_decls = load_stdlib ~for_js:(parse_target !target_str = March_tir.Llvm_emit.Js) () in
  (* Files pulled in by import resolution (source dir / MARCH_LIB_PATH) are
     user code too: diagnostics pointing into them must be fatal even though
     they were not listed on the command line. *)
  let import_user_files = ref [] in
  (* The resolver's errors (an unresolved import; under dependency grants a
     module defined on two sides, [dep_module_conflict]), from every file's
     [resolve_imports] call.  Fatal, as in `march --check` and a build;
     before 2026-12-13 they were dropped and the first module silently won. *)
  let resolve_errors = ref [] in
  let resolve_warnings = ref [] in
  (* Each listed file's declarations before desugaring, for the refinement
     audit's view of what desugaring dropped ([run_refine_passes]). *)
  let pre_desugar = ref [] in
  (* One resolver session for the whole check: the per-file calls below share
     their file reads, lookups and reachability verdicts instead of redoing
     them for every listed file (Resolver's [session] doc). *)
  let resolve_session = March_resolver.Resolver.new_session () in
  (* Parse and desugar each file; collect all declarations *)
  let all_decls = List.concat_map (fun filename ->
    let src =
      try read_file filename
      with Sys_error msg ->
        Printf.eprintf "march: %s\n" msg; exit 1
    in
    let module_ast =
      match March_parser.Parse.module_ ~filename src with
      | Ok m -> m
      | Error diags ->
        List.iter (fun d ->
          Printf.eprintf "%s\n"
            (March_errors.Errors.render_diagnostic ~src ~filename d)) diags;
        exit 1
    in
    pre_desugar := March_ast.Ast.DMod (module_ast.March_ast.Ast.mod_name, March_ast.Ast.Public,
                                       module_ast.March_ast.Ast.mod_decls, March_ast.Ast.dummy_span)
                   :: !pre_desugar;
    let desugared = March_desugar.Desugar.desugar_module module_ast in
    (* Record which modules this file declares, top-level and nested, so caps
       mode can filter to the package's own code. *)
    (let names = ref [ desugared.March_ast.Ast.mod_name.March_ast.Ast.txt ] in
     let rec walk prefix decls =
       List.iter (fun (d : March_ast.Ast.decl) ->
           match d with
           | March_ast.Ast.DMod (n, _, inner, _) ->
             let q = if prefix = "" then n.March_ast.Ast.txt
                     else prefix ^ "." ^ n.March_ast.Ast.txt in
             names := q :: n.March_ast.Ast.txt :: !names;
             walk q inner
           | _ -> ()) decls
     in
     walk "" desugared.March_ast.Ast.mod_decls;
     Hashtbl.replace file_modules filename !names);
    let (file_resolve_errors, extra_decls, user_files) =
      resolve_imports ~session:resolve_session ~source_file:filename desugared
        ~on_warning:(fun d ->
            if not (List.mem d !resolve_warnings) then
              resolve_warnings := !resolve_warnings @ [ d ]) in
    resolve_errors := !resolve_errors @ file_resolve_errors;
    import_user_files := user_files @ !import_user_files;
    (* [extra_decls] (this file's auto-discovered/imported modules) must stay
       FLAT top-level siblings of this file's own DMod, not merged into its
       body — nesting them one level in (a) gives them the wrong qualified
       name (Module.name becomes EntryFile.Module.name — the exact hazard
       [resolve_imports]'s own doc comment warns against) and (b) hides
       cross-file duplicates from the dedup pass below: when checking
       multiple files together, each file's OWN [resolve_imports] call
       independently auto-discovers the whole search path (its dedup tables
       are scoped to that one call), so two files that both see the same
       shared dependency each produce their own copy of it — only visible
       to dedup if both copies land as top-level siblings here. *)
    (* One of several checked files is a module to the others, as an import of
       it is (a program checked alone is an entry, whose name replaces
       nothing). *)
    if List.length files > 1 then begin
      match March_resolver.Resolver.stdlib_replacement
              desugared.March_ast.Ast.mod_name filename with
      | March_resolver.Resolver.Unrelated -> ()
      | March_resolver.Resolver.Reserved e ->
        if not (List.mem e !resolve_errors) then resolve_errors := !resolve_errors @ [ e ]
      | March_resolver.Resolver.Replaces d ->
        if not (List.mem d !resolve_warnings) then
          resolve_warnings := !resolve_warnings @ [ d ]
    end;
    [March_ast.Ast.DMod (desugared.March_ast.Ast.mod_name,
                         March_ast.Ast.Public,
                         desugared.March_ast.Ast.mod_decls,
                         March_ast.Ast.dummy_span)]
    @ extra_decls
  ) files in
  (* [resolve_imports] auto-discovers the WHOLE library search path on every
     call, with its dedup tables scoped to that single call — so calling it
     once per [files] entry (above) independently re-embeds every shared
     transitive import once per file that (directly or auto-discovered-ly)
     pulls it in.  For N files sharing common dependencies this blows up the
     combined module to N copies of the shared decls (confirmed: verified
     against a live project, error-message repeat count scaled exactly
     linearly with file count, and total time compounded far worse than
     linearly on top of that — 5 files took 24x longer than 1).  Every
     top-level decl this loop produces is a whole-module DMod, and a given
     module name always maps to exactly one file (one-mod-per-file
     convention), so any two DMods sharing a name ARE the same module —
     keep only the first occurrence. *)
  let seen_mod_names : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  let all_decls = List.filter (function
    | March_ast.Ast.DMod ({March_ast.Ast.txt = mn; _}, _, _, _) ->
      if Hashtbl.mem seen_mod_names mn then false
      else begin Hashtbl.add seen_mod_names mn (); true end
    | _ -> true
  ) all_decls in
  (* Interface laws whose impl and interface are in different files. *)
  let all_decls = March_desugar.Desugar.link_program all_decls in
  (* If a checked file's own module name shadows a stdlib module (e.g. a
     project's own `mod Crypto do` — the exact scenario [compile]'s
     [extern_mod_names] below already guards against for the single-file
     --check/--compile path), strip the stdlib copy so the project's
     definition is the sole one.  Without this, both DMods named "Crypto"
     end up in the combined module and corrupt unrelated typecheck state:
     confirmed live — an unrelated user file shadowing stdlib Crypto made a
     completely different module's own constructor (`PgTarget`, from a
     third file) become unresolvable, with no diagnostic pointing at the
     real cause. *)
  let stdlib_decls_unshadowed_count = List.length stdlib_decls in
  let stdlib_decls = List.filter (function
    | March_ast.Ast.DMod ({March_ast.Ast.txt = mn; _}, _, _, _) ->
      not (Hashtbl.mem seen_mod_names mn)
    | _ -> true
  ) stdlib_decls in
  let no_shadowing = List.length stdlib_decls = stdlib_decls_unshadowed_count in
  if not (List.for_all is_shipped_stdlib_file files) then
    check_no_prelude_collision_decls ~stdlib_decls all_decls;
  (* As in [compile]: a file under the stdlib root is the stdlib's by
     provenance; `--stdlib-source` says so for any other spelling. *)
  (* The capability checks, as `march --check` runs them (ocap phase 3): the
     typecheck-side ceiling during the check, which must know the stdlib's
     files so prelude uses are not charged to user modules; the TIR-side
     checks after it (below).  `march caps` reports capabilities rather than
     verdicts, so it runs neither. *)
  March_typecheck.Typecheck.stdlib_source_files := stdlib_span_files stdlib_decls;
  March_typecheck.Typecheck.cap_strict_ceiling := !cap_strict && not emit_caps;
  (* `march check` runs the refinement passes (below), [Panic_surface_by_proof]
     among them, so the typechecker leaves the contracted `cap no_panic` names
     to it, as in [compile].  `march caps` runs none and keeps the ban.  Read
     during the check, so set before it. *)
  March_typecheck.Typecheck.proof_based_panic_surface := not emit_caps;
  set_library_lint files;
  if !stdlib_source then
    List.iter (fun f ->
        March_typecheck.Typecheck.stdlib_source_files :=
          f :: !March_typecheck.Typecheck.stdlib_source_files)
      files;
  (* Build a synthetic module of just the user's own decls and type-check it,
     seeded from the cached stdlib typecheck env (see [get_stdlib_tc_env])
     instead of re-typechecking stdlib combined with user code from scratch —
     UNLESS a user file shadows a stdlib module name, in which case the
     cached (full, unshadowed) stdlib env would be wrong for this project;
     that's rare enough to just fall back to the slower from-scratch
     combined check rather than parameterize the cache key on the shadow set. *)
  let dummy_span = March_ast.Ast.{
    file = ""; start_line = 0; start_col = 0; end_line = 0; end_col = 0
  } in
  let (errors, check_type_map) =
    if no_shadowing then begin
      let seed_env = get_stdlib_tc_env
        ~for_js:(parse_target !target_str = March_tir.Llvm_emit.Js) stdlib_decls in
      let user_only = {
        March_ast.Ast.mod_name = { March_ast.Ast.txt = "LibCheck"; span = dummy_span };
        March_ast.Ast.mod_decls = all_decls;
      } in
      let (errs, tm, env) =
        March_typecheck.Typecheck.check_module_core ~seed_env user_only in
      caps_env := Some env;
      (errs, tm)
    end else begin
      let combined = {
        March_ast.Ast.mod_name = { March_ast.Ast.txt = "LibCheck"; span = dummy_span };
        March_ast.Ast.mod_decls = stdlib_decls @ all_decls;
      } in
      (* check_module_full rather than check_module: it additionally returns
         the typecheck env, which caps mode needs.  This branch runs whenever a
         package shadows a stdlib module name — bastion does — so without it
         `march caps` failed on exactly those packages with "capability
         closures unavailable". *)
      let (errs, tm, env) =
        March_typecheck.Typecheck.check_module_full combined in
      caps_env := Some env;
      (errs, tm)
    end
  in
  March_driver.Stdlib_replace.report ~errors ~stdlib_decls ~user_decls:all_decls;
  let diags = March_errors.Errors.sorted errors in
  let lib_files =
    List.sort_uniq String.compare (files @ !import_user_files) in
  let is_user_file (d : March_errors.Errors.diagnostic) =
    List.mem d.span.March_ast.Ast.file lib_files ||
    is_grant_manifest d.span.March_ast.Ast.file ||
    d.span.March_ast.Ast.file = "" ||
    d.span.March_ast.Ast.file = "<unknown>"
  in
  let user_diags severity = List.filter (fun d ->
    is_user_file d && d.March_errors.Errors.severity = severity
  ) diags in
  let user_errors   = user_diags March_errors.Errors.Error in
  let user_warnings = user_diags March_errors.Errors.Warning in
  let print_diag label (d : March_errors.Errors.diagnostic) =
    Printf.eprintf "%s:%d:%d: %s: %s\n"
      d.span.March_ast.Ast.file
      d.span.March_ast.Ast.start_line
      d.span.March_ast.Ast.start_col
      label
      (March_errors.Errors.headline_with_code d)
  in
  (* Each file's [resolve_imports] walks the whole search path, so one
     conflict is found once per checked file: report it once.  A resolver
     error is the build's, whichever file its span names.

     A module that one of the listed files declares is in this check, so an
     import of it from another listed file is not unresolved, even though
     that file's own [resolve_imports] could not find it on the search path
     (`march check app.march lib/logger.march`, where app.march imports the
     logger's module). Every other resolver error stands. *)
  let listed_modules =
    List.concat_map (fun f ->
        Option.value ~default:[] (Hashtbl.find_opt file_modules f)) files in
  let resolve_errors =
    List.filter (fun e ->
        match March_resolver.Resolver.unresolved_module e with
        | Some m -> not (List.mem m listed_modules)
        | None -> true)
      !resolve_errors in
  let resolve_diags =
    List.map March_resolver.Resolver.diagnostic_of_error
      (List.sort_uniq compare resolve_errors) in
  let user_errors = resolve_diags @ user_errors in
  let user_warnings = !resolve_warnings @ user_warnings in
  (* The refinement passes, as `march --check` runs them, once the combined
     program typechecks (todo 2026-12-16-march-check-runs-no-refinement-
     checks).  `march caps` reports capabilities, not verdicts: none. *)
  let user_errors, user_warnings =
    if user_errors <> [] || emit_caps then (user_errors, user_warnings)
    else begin
      let ctx = March_errors.Errors.create () in
      let whole = {
        March_ast.Ast.mod_name = { March_ast.Ast.txt = "LibCheck"; span = dummy_span };
        March_ast.Ast.mod_decls = stdlib_decls @ all_decls;
      } in
      let filename = List.hd files in
      run_refine_passes ~stdlib_decls ~pre_desugar_decls:(List.rev !pre_desugar)
        ~type_map:check_type_map ~filename ~user_files:lib_files
        ?skip_stdlib_bodies:
          (Option.map
             (fun _ f -> not (List.mem f lib_files) && March_typecheck.Typecheck_builtins.file_is_stdlib f)
             (refine_skip_stdlib_bodies ~filename))
        ctx whole;
      let refine_diags sev =
        List.filter (fun (d : March_errors.Errors.diagnostic) -> is_user_file d && d.severity = sev)
          (March_errors.Errors.sorted ctx) in
      (refine_diags March_errors.Errors.Error, user_warnings @ refine_diags March_errors.Errors.Warning)
    end
  in
  List.iter (print_diag "warning") user_warnings;
  List.iter (print_diag "error") user_errors;
  if user_errors <> [] then begin
    if emit_caps then
      Printf.eprintf
        "march caps: %d error(s) — a package that does not typecheck has no \
         knowable capability set; refusing to report a partial one\n"
        (List.length user_errors);
    exit 1
  end;
  (* Allocation contracts, as `march --check` judges them: lower the combined
     program and run the build's post-lower pipeline (no emission), only when
     the checked code carries a `cap no_alloc` module or an @[no_alloc]
     function.  `march caps` reports capabilities, not verdicts; skip it. *)
  if not emit_caps then begin
    let program decls = {
      March_ast.Ast.mod_name = { March_ast.Ast.txt = "LibCheck"; span = dummy_span };
      March_ast.Ast.mod_decls = decls;
    } in
    (* One program value for both TIR-side passes, so they can share one
       lowering and pipeline run ([Contract_pipeline.shared_check]): native
       only, as `march check` never runs in test mode. *)
    let whole = program (stdlib_decls @ all_decls) in
    let user_decls = March_tir.Alloc_contract.collect (program all_decls) in
    let is_js = parse_target !target_str = March_tir.Llvm_emit.Js in
    let shared =
      if is_js then None
      else
        March_tir.Contract_pipeline.shared_check ~type_map:check_type_map
          ~opt:!opt_enabled
          ~full:(March_tir.Contract_pipeline.check_contracts_needed ~user_decls ~user_ast:all_decls whole)
          whole in
    let contract_diags =
      List.filter is_user_file
        (March_tir.Contract_pipeline.check_contracts ~type_map:check_type_map
           ?shared ~opt:!opt_enabled ~user_decls ~user_ast:all_decls whole)
    in
    let sev_is sev (d : March_errors.Errors.diagnostic) = d.severity = sev in
    List.iter (print_diag "warning")
      (List.filter (sev_is March_errors.Errors.Warning) contract_diags);
    List.iter (print_diag "error")
      (List.filter (sev_is March_errors.Errors.Error) contract_diags);
    if List.exists (sev_is March_errors.Errors.Error) contract_diags then exit 1;
    (* The capability ceiling and host scopes, on lowered TIR. *)
    match !caps_env with
    | None -> ()
    | Some tc_env ->
      let filename = List.hd files in
      let input = {
        March_driver.Cap_static.desugared = whole;
        stdlib_decls; tc_env; type_map = check_type_map;
        src = (try read_file filename with Sys_error _ -> "");
        filename; read_file; cap_strict = !cap_strict } in
      let fs =
        cap_findings_of input
          (March_driver.Cap_static.check_program ?shared ~opt:!opt_enabled ~is_js input) in
      List.iter (function
          | March_driver.Cap_static.Bare text -> prerr_string text
          | March_driver.Cap_static.Diag d ->
            print_diag
              (if d.severity = March_errors.Errors.Error then "error" else "warning") d)
        fs;
      if cap_findings_rejected fs then exit 1
  end;
  if emit_caps then begin
    match !caps_env with
    | None ->
      Printf.eprintf
        "march caps: capability closures unavailable (no-shadowing mode is \
         required to expose the typecheck env)\n";
      exit 1
    | Some env ->
      (* Keep only functions belonging to the modules the LISTED files declare.
         Imported deps and stdlib are excluded: including them re-creates the
         app-invariant "needs everything" union. *)
      let own_mods = Hashtbl.create 16 in
      List.iter (fun f ->
          match Hashtbl.find_opt file_modules f with
          | Some names -> List.iter (fun n -> Hashtbl.replace own_mods n ()) names
          | None -> ())
        files;
      let belongs qname =
        match String.index_opt qname '.' with
        | None -> Hashtbl.mem own_mods qname
        | Some i -> Hashtbl.mem own_mods (String.sub qname 0 i)
      in
      (* A function's own builtins, plus what it reaches through the stdlib
         functions it calls (`Socket.connect`, `File.read`): a package
         reaches the network through the stdlib wrapper just as surely as
         through the builtin, and this record feeds `forge audit`, where
         under-reporting is the dangerous direction. *)
      let mediated = March_typecheck.Typecheck.fn_stdlib_mediated_caps env in
      let caps =
        List.concat_map
          (fun (qname, cs) -> if belongs qname then cs @ mediated qname else [])
          (March_typecheck.Typecheck.fn_own_capability_closures env)
        |> List.sort_uniq String.compare
        |> March_caps.Cap_lattice.normalize
        |> List.sort String.compare
      in
      Printf.printf "{\"caps\":[%s]}\n"
        (String.concat "," (List.map (Printf.sprintf "%S") caps));
      exit 0
  end;
  exit 0

(* ── Phase 10: GC trace analyser ────────────────────────────────────── *)
(*
 * Reads a gc.jsonl file produced by MARCH_TRACE_GC=1 and reports:
 *   - leaked objects   (alloc'd but never freed at program end)
 *   - double frees     (free event for an already-freed address)
 *   - negative RCs     (dec_ref whose post-decrement RC < 0)
 *)
let analyze_gc_trace path =
  let ic = try open_in path
           with Sys_error _ ->
             Printf.eprintf "march analyze-trace: cannot open '%s'\n" path;
             exit 1
  in
  (* Minimal JSON field scanner — pure OCaml, no external deps.
     Handles "key":"string_val" and "key":number_val forms. *)
  let str_find haystack needle from =
    let hl = String.length haystack and nl = String.length needle in
    let r = ref (-1) and i = ref from in
    while !i <= hl - nl && !r < 0 do
      if String.sub haystack !i nl = needle then r := !i else incr i
    done; !r
  in
  let get_field json key =
    let ps = "\"" ^ key ^ "\":\"" in
    let pn = "\"" ^ key ^ "\":" in
    let i  = str_find json ps 0 in
    if i >= 0 then
      let s = i + String.length ps in
      (match String.index_from_opt json s '"' with
       | Some e -> Some (String.sub json s (e - s))
       | None   -> None)
    else
      let j = str_find json pn 0 in
      if j >= 0 then
        let s = j + String.length pn in
        let e = ref s in
        while !e < String.length json &&
              (let c = json.[!e] in (c >= '0' && c <= '9') || c = '-') do
          incr e
        done;
        if !e > s then Some (String.sub json s (!e - s)) else None
      else None
  in
  let live  : (string, int * int) Hashtbl.t = Hashtbl.create 4096 in
  let freed : (string, bool)      Hashtbl.t = Hashtbl.create 1024 in
  let n_alloc = ref 0 and n_free = ref 0 and n_inc = ref 0 and n_dec = ref 0 in
  let n_double = ref 0 and n_neg = ref 0 and lno = ref 0 in
  (try while true do
    let line = String.trim (input_line ic) in
    incr lno;
    if line <> "" then begin
      let ev   = Option.value ~default:"" (get_field line "event") in
      let addr = Option.value ~default:"" (get_field line "addr")  in
      let rc   = Option.fold  ~none:0 ~some:int_of_string (get_field line "rc") in
      match ev with
      | "alloc" ->
        incr n_alloc;
        Hashtbl.replace live addr (rc, !lno);
        Hashtbl.remove freed addr
      | "free" ->
        incr n_free;
        if Hashtbl.mem freed addr then incr n_double
        else begin Hashtbl.remove live addr; Hashtbl.replace freed addr true end
      | "immortal" ->
        (* A string literal's shared cell (march_string_lit_static): lives for
           the program by design, never a leak. *)
        Hashtbl.remove live addr
      | "inc_ref" ->
        incr n_inc;
        (match Hashtbl.find_opt live addr with
         | Some (_, eno) -> Hashtbl.replace live addr (rc, eno)
         | None -> ())
      | "dec_ref" ->
        incr n_dec;
        (match Hashtbl.find_opt live addr with
         | Some (_, eno) ->
           if rc < 0 then incr n_neg;
           Hashtbl.replace live addr (rc, eno)
         | None -> ())
      | _ -> ()
    end
  done with End_of_file -> ());
  close_in ic;
  let n_leaked = Hashtbl.length live in
  Printf.printf "March GC Trace Analysis: %s\n" path;
  Printf.printf "  events        : alloc=%d  free=%d  inc_ref=%d  dec_ref=%d\n"
    !n_alloc !n_free !n_inc !n_dec;
  Printf.printf "  leaked objects: %d\n" n_leaked;
  Printf.printf "  double frees  : %d\n" !n_double;
  Printf.printf "  negative RCs  : %d\n" !n_neg;
  let ok = n_leaked = 0 && !n_double = 0 && !n_neg = 0 in
  if ok then print_string "  result: OK\n"
  else begin
    if n_leaked > 0 then begin
      Printf.eprintf "error: %d leaked object(s)\n" n_leaked;
      let shown = ref 0 in
      Hashtbl.iter (fun addr (rc, eno) ->
        if !shown < 10 then begin
          Printf.eprintf "  leak: addr=%-18s rc=%-3d (alloc at event #%d)\n" addr rc eno;
          incr shown
        end
      ) live;
      if n_leaked > 10 then
        Printf.eprintf "  … and %d more\n" (n_leaked - 10)
    end;
    if !n_double > 0 then
      Printf.eprintf "error: %d double-free(s)\n" !n_double;
    if !n_neg   > 0 then
      Printf.eprintf "error: %d negative reference count(s)\n" !n_neg
  end;
  exit (if ok then 0 else 1)

let () =
  (* Colour — priority: MARCH_COLOR env > NO_COLOR env > TERM=dumb > isatty. *)
  March_errors.Errors.use_color := (
    match Sys.getenv_opt "MARCH_COLOR" with
    | Some "always" -> true
    | Some "never"  -> false
    | _ ->
      Sys.getenv_opt "NO_COLOR" = None
      && Sys.getenv_opt "TERM" <> Some "dumb"
      && Unix.isatty Unix.stderr
  )

let () =
  (* Register the runtime directory with the CAS before anything can compute a
     compilation_hash, so the cache key always digests the sources this process
     will actually compile (see [runtime_dir]). *)
  ignore (Lazy.force runtime_dir)

(* The interpreter's `use` follows the typechecker's import rule. *)
let () =
  March_eval.Eval.internal_import_blocked := (fun ~def ~at ->
      March_typecheck.Typecheck_builtins.(
        span_is_stdlib def && not (span_may_name_internal at)))

let () =
  (* Handle subcommands before Arg.parse *)
  let argv = Sys.argv in
  if Array.length argv >= 2 && (argv.(1) = "--version" || argv.(1) = "-version") then begin
    (* Version.version is generated by bin/dune from dune's own
       %{version:march} variable (the (version ...) field in dune-project),
       instead of a literal that silently rots every release (this one was
       already stale: still said 0.1.0 at 0.1.1/0.2.0). *)
    Printf.printf "march %s\n" Version.version;
    exit 0
  end;
  if Array.length argv >= 2 && argv.(1) = "fmt" then begin
    let rest = Array.to_list (Array.sub argv 2 (Array.length argv - 2)) in
    run_fmt rest
  end;
  if Array.length argv >= 2 && argv.(1) = "gpu" then begin
    let check ~filename parsed =
      let errors = March_errors.Errors.create () in
      let desugared = March_desugar.Desugar.desugar_module ~errors parsed in
      let resolve_errors, imports, _ =
        resolve_imports ~source_file:filename desugared
          ~on_warning:(March_errors.Errors.report errors) in
      List.iter (fun e ->
        March_errors.Errors.report errors (March_resolver.Resolver.diagnostic_of_error e))
        resolve_errors;
      let stdlib_decls =
        March_resolver.Resolver.drop_replaced_stdlib ~decls:imports (load_stdlib ()) in
      March_typecheck.Typecheck.stdlib_source_files := stdlib_span_files stdlib_decls;
      let desugared = { desugared with March_ast.Ast.mod_decls =
        stdlib_decls @ March_desugar.Desugar.link_program (imports @ desugared.mod_decls) } in
      fst (March_typecheck.Typecheck.check_module ~errors desugared)
    in
    exit (Gpu.run ~check (Array.sub argv 1 (Array.length argv - 1)))
  end;
  if Array.length argv >= 2 && argv.(1) = "check" then begin
    let rest = Array.to_list (Array.sub argv 2 (Array.length argv - 2)) in
    let flag, rest = peel_dep_grants rest in
    install_dep_grants ?flag ();
    (* `--library` anywhere among the files, as forge passes it. *)
    if List.mem "--library" rest then library := true;
    let rest = List.filter (fun a -> a <> "--library") rest in
    run_check_cmd rest
  end;
  (* `march caps <files...>` — the package's inferred capability set as JSON.
     Same loading path as `check` so sibling/dependency imports resolve. *)
  if Array.length argv >= 2 && argv.(1) = "caps" then begin
    let rest = Array.to_list (Array.sub argv 2 (Array.length argv - 2)) in
    let flag, rest = peel_dep_grants rest in
    install_dep_grants ?flag ();
    run_check_cmd ~emit_caps:true rest
  end;
  if Array.length argv >= 2 && argv.(1) = "test" then begin
    let rest = Array.to_list (Array.sub argv 2 (Array.length argv - 2)) in
    let flag, rest = peel_dep_grants rest in
    install_dep_grants ?flag ();
    run_test_cmd rest
  end;
  (* Phase 10: GC trace validator — see analyze_gc_trace below. *)
  if Array.length argv >= 2 && argv.(1) = "analyze-trace" then begin
    let path = if Array.length argv >= 3 then argv.(2) else "trace/gc/gc.jsonl" in
    analyze_gc_trace path
  end;
  if Array.length argv >= 2 && argv.(1) = "warm-cache" then begin
    let t0 = Unix.gettimeofday () in
    (* 1. Parse + desugar stdlib (populates AST cache) *)
    let stdlib_decls = load_stdlib () in
    let t1 = Unix.gettimeofday () in
    Printf.printf "stdlib AST:      %.3fs\n%!" (t1 -. t0);
    (* 2. Typecheck stdlib (populates TC env cache) *)
    let type_map = Hashtbl.create 64 in
    let base_tc = March_typecheck.Typecheck.base_env
      (March_errors.Errors.create ()) type_map in
    let tc_pre = March_repl.Repl.preregister_stdlib_types base_tc stdlib_decls in
    let content_hash = March_repl.Repl.stdlib_content_hash stdlib_decls in
    (match March_repl.Repl.load_cached_tc_env ~content_hash ~type_map with
     | Some _ ->
       let t2 = Unix.gettimeofday () in
       Printf.printf "tc_env:          %.3fs (cached)\n%!" (t2 -. t1)
     | None ->
       let (_e0, tc0) = March_repl.Repl.load_decls_into_env
         March_eval.Eval.base_env tc_pre stdlib_decls in
       March_repl.Repl.save_cached_tc_env ~content_hash tc0;
       let t2 = Unix.gettimeofday () in
       Printf.printf "tc_env:          %.3fs (built + cached)\n%!" (t2 -. t1));
    (* 2b. Typecheck stdlib via [get_stdlib_tc_env] too — the SEPARATE cache
       `march file.march` actually reads (see the perf-startup comment on
       [get_stdlib_tc_env] above): the REPL's cache warmed just above is a
       different cache/mechanism (fold-based, its own filename prefix), so
       warming only that one left `march warm-cache` NOT warming the cache
       the CLI file-run path depends on — its own hit/miss timing already
       happens inside [get_stdlib_tc_env] via [load_from_cache], so this
       call alone is enough to populate it on a miss. *)
    let t2b_0 = Unix.gettimeofday () in
    ignore (get_stdlib_tc_env ~for_js:false stdlib_decls);
    let t2b_1 = Unix.gettimeofday () in
    Printf.printf "tc_env (cli):    %.3fs\n%!" (t2b_1 -. t2b_0);
    (* 3. Compile C runtime .so *)
    let t3 = Unix.gettimeofday () in
    let runtime_so = ensure_runtime_so () in
    let t4 = Unix.gettimeofday () in
    Printf.printf "runtime .so:     %.3fs\n%!" (t4 -. t3);
    (* 4. Precompile stdlib .so *)
    let jit_ctx = March_jit.Repl_jit.create ~runtime_so
      ~extra_libs:(Option.to_list !March_eval.Eval.ffi_shim_so) () in
    March_repl.Repl.maybe_precompile_stdlib (Some jit_ctx) ~stdlib_decls ~type_map;
    March_jit.Repl_jit.cleanup jit_ctx;
    let t5 = Unix.gettimeofday () in
    Printf.printf "stdlib .so:      %.3fs\n%!" (t5 -. t4);
    Printf.printf "total:           %.3fs\n%!" (t5 -. t0);
    exit 0
  end;
  if Array.length argv >= 2 && argv.(1) = "repl" then begin
    (* `march repl [file.march] [--grant SCOPES] [--ffi-c C] [--ffi-input FILE] [--ffi-link FLAG] [--ffi-so SO]`.
       This branch runs before Arg.parse, so the FFI flags are peeled off here
       the same way the `test` subcommand does it; the first non-flag argument
       is the preload file.  Without this, a REPL preloading a project whose
       deps declare [[ffi]] sources (forge interactive) resolves no extern
       symbols. *)
    let preload_file = ref None in
    let rec parse_repl_args = function
      | [] -> ()
      | "--ffi-c" :: v :: rest -> ffi_c_files := v :: !ffi_c_files; parse_repl_args rest
      | "--ffi-input" :: v :: rest -> ffi_inputs := v :: !ffi_inputs; parse_repl_args rest
      | "--ffi-link" :: v :: rest -> ffi_link_flags := v :: !ffi_link_flags; parse_repl_args rest
      | "--ffi-so" :: v :: rest -> March_eval.Eval.ffi_shim_so := Some v; parse_repl_args rest
      (* --grant narrows the REPL's launch authority, as MARCH_GRANT does
         (ocap phase 4, design §21). *)
      | "--grant" :: v :: rest -> set_grant_flag v; parse_repl_args rest
      | [ "--grant" ] ->
        prerr_endline "march: --grant needs a value: a scope list, e.g. --grant 'IO.Console'";
        exit 2
      | a :: rest ->
        if !preload_file = None then preload_file := Some a;
        parse_repl_args rest
    in
    let dep_grants_flag, repl_args =
      peel_dep_grants (Array.to_list (Array.sub argv 2 (Array.length argv - 2))) in
    install_dep_grants ?flag:dep_grants_flag ();
    parse_repl_args repl_args;
    let preload_file = !preload_file in
    (* Dependency grants (ocap phase 6): the REPL's own load path does not run
       the whole-program type check, so the static grant checks (each grant's
       validity, a file on both sides of a granted root, a reached violation)
       would never run on its entry.  Under grants, check the entry exactly
       as `march --check` does, in a child, and refuse to load it when a
       grant diagnostic comes back.  No grants: nothing runs. *)
    let grant_check (f : string) : (unit, string * string) result =
      if March_caps.Dep_grants.active () = [] && March_caps.Dep_grants.edges () = []
      then Ok ()
      else begin
        let cmd =
          Printf.sprintf "%s%s --check %s 2>&1"
            (Filename.quote Sys.executable_name)
            (match dep_grants_flag with
             | Some g -> " --dep-grants " ^ Filename.quote g
             | None -> "")
            (Filename.quote f)
        in
        let ic = Unix.open_process_in cmd in
        let out = In_channel.input_all ic in
        let status = Unix.close_process_in ic in
        (* Fail closed: a child that crashed, was killed, or failed with no
           diagnostic never finished the grant checks.  An entry with
           ordinary errors (exit 1 with rendered diagnostics) still loads:
           the REPL reports those itself, as it does without grants. *)
        match March_caps.Dep_grants.preload_check_verdict status out with
        | March_caps.Dep_grants.Load -> Ok ()
        | March_caps.Dep_grants.Refuse why -> Error (out, why)
      end
    in
    let refusal f (out, why) =
      Printf.sprintf "march repl: not loading %s: %s%s" f why
        (if out = "" then "" else " (see above)")
    in
    (match preload_file with
     | Some f ->
       (match grant_check f with
        | Ok () -> ()
        | Error ((out, _) as r) ->
          prerr_string out;
          prerr_endline (refusal f r);
          exit 1)
     | None -> ());
    (* A file loaded later with `:load` (or `:reload`) gets the same check,
       in both REPL modes; a refused file is not loaded and the session
       goes on. *)
    March_repl.Repl.load_check := (fun f ->
        match grant_check f with
        | Ok () -> Ok ()
        | Error ((out, _) as r) -> Error (out ^ refusal f r));
    setup_interpreter_ffi ();
    let runtime_so = ensure_runtime_so () in
    let jit_ctx = March_jit.Repl_jit.create ~runtime_so
      ~extra_libs:(Option.to_list !March_eval.Eval.ffi_shim_so) () in
    Fun.protect
      ~finally:(fun () -> March_jit.Repl_jit.cleanup jit_ctx)
      (fun () ->
        March_repl.Repl.run ~stdlib_decls:(load_stdlib ())
          ~jit_ctx:(Some jit_ctx) ~preload_file ());
    exit 0
  end;
  if Array.length argv >= 2 && argv.(1) = "dap" then begin
    (* Debug Adapter Protocol server (editor debugger).
       The program to debug is supplied by the editor via the DAP `launch`
       request, not on the command line. We run it through the interpreter
       under a debug context driven by the DAP session. *)

    (* The interpreter honours dependency grants (ocap phase 6), so the
       debugger loads them as a run does: `--dep-grants FILE`, else
       MARCH_DEP_GRANTS. *)
    let dep_grants_flag, _ =
      peel_dep_grants (Array.to_list (Array.sub argv 2 (Array.length argv - 2))) in
    install_dep_grants ?flag:dep_grants_flag ();

    (* A launch configuration's `env` reaches the server as the `launch`
       request's arguments, not as this process's environment.  The program
       runs in this process, so the two variables that decide what is loaded
       and under which grants are applied here, per launch: MARCH_LIB_PATH
       (the dependencies' modules) and MARCH_DEP_GRANTS (reinstalled with
       [Dep_grants.set_active]; `--dep-grants FILE` on the server's command
       line still wins).  A bad grants file fails the launch (the message
       reaches the editor as stderr output), it does not end the server. *)
    let apply_launch_env env =
      List.iter (fun (k, v) ->
          if k = "MARCH_LIB_PATH" || k = March_caps.Dep_grants.env_var then Unix.putenv k v)
        env;
      if List.exists (fun (k, _) -> k = "MARCH_LIB_PATH" || k = March_caps.Dep_grants.env_var) env
      then begin
        let module G = March_caps.Dep_grants in
        match G.load_file ?flag:dep_grants_flag () with
        | Ok (gs, edges) -> G.set_active ~edges gs
        | Error (msg, line) ->
          let file =
            match dep_grants_flag with
            | Some f -> f
            | None -> Option.value (Sys.getenv_opt G.env_var) ~default:""
          in
          failwith
            (Printf.sprintf "march: invalid dependency grants file %s%s: %s" file
               (match line with Some n -> ":" ^ string_of_int n | None -> "")
               msg)
      end
    in

    (* Build a runnable for a source path: parse → desugar → load the modules
       on the library path → prepend stdlib → run_module (the same shape as
       the interpreter run path). The session installs the debug context;
       this thunk must not install its own. *)
    let make_program ~env path () =
      apply_launch_env env;
      let src =
        let ic = open_in path in
        let n = in_channel_length ic in
        let b = Bytes.create n in
        really_input ic b 0 n; close_in ic; Bytes.to_string b
      in
      let lexbuf = Lexing.from_string src in
      lexbuf.Lexing.lex_curr_p <-
        { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
      let module_ast =
        March_parser.Parse.module_of_lexbuf lexbuf in
      let desugared = March_desugar.Desugar.desugar_module module_ast in
      (* The modules beside the program and on MARCH_LIB_PATH, as a run
         loads them: a dependency's code is on the debugged program's path. *)
      let desugared, extra_decls =
        let (resolve_errors, extra_decls, _user_files) =
          resolve_imports ~source_file:path desugared
            ~on_warning:(fun d ->
                prerr_endline (March_errors.Errors.headline_with_code d)) in
        (match resolve_errors with
         | [] -> ()
         | e :: _ ->
           failwith
             (March_errors.Errors.headline_with_code
                (March_resolver.Resolver.diagnostic_of_error e)));
        (if extra_decls = [] then desugared
         else
           { desugared with
             March_ast.Ast.mod_decls =
               March_desugar.Desugar.link_program
                 (extra_decls @ desugared.March_ast.Ast.mod_decls) }),
        extra_decls
      in
      let stdlib_decls =
        March_resolver.Resolver.drop_replaced_stdlib ~decls:extra_decls (load_stdlib ()) in
      (* No typecheck here, so erase straight after desugaring (§4.5). *)
      let desugared =
        erase_lemmas_in
          ~whole:{ desugared with March_ast.Ast.mod_decls = stdlib_decls @ desugared.March_ast.Ast.mod_decls }
          desugared
      in
      if not (is_shipped_stdlib_file path) then
        check_no_prelude_collision ~stdlib_decls desugared;
      let combined =
        { desugared with
          March_ast.Ast.mod_decls = stdlib_decls @ desugared.March_ast.Ast.mod_decls } in
      March_eval.Eval.module_loader := Some (fun mod_name ->
        match March_modules.Module_registry.find_stdlib_file mod_name with
        | None -> ()
        | Some p -> March_eval.Eval.eval_stdlib_decls (load_stdlib_file p));
      March_eval.Eval.clear_march_stack ();
      March_eval.Eval.run_module combined
    in

    (* Take over fd 1 for the DAP protocol: keep the original stdout for framed
       DAP messages and redirect the program's own stdout to a pipe that we
       forward as DAP `output` events. *)
    let real_out_fd = Unix.dup Unix.stdout in
    let real_oc = Unix.out_channel_of_descr real_out_fd in
    let (pipe_r, pipe_w) = Unix.pipe () in
    Unix.dup2 pipe_w Unix.stdout;
    Unix.close pipe_w;
    set_binary_mode_in stdin true;

    let session =
      March_dap.Dap_session.create ~ic:stdin ~oc:real_oc ~make_program in
    let _reader =
      Thread.create (fun () ->
          let buf = Bytes.create 4096 in
          let rec loop () =
            match Unix.read pipe_r buf 0 4096 with
            | 0 -> ()
            | n ->
              March_dap.Dap_session.send_output session
                ~category:"stdout" (Bytes.sub_string buf 0 n);
              loop ()
            | exception _ -> ()
          in loop ()) ()
    in
    March_dap.Dap_session.serve session;
    exit 0
  end;
  let files = ref [] in
  let prog_args = ref None in
  let specs = [
    ("--dep-grants", Arg.String (fun f -> dep_grants_flag := Some f),
     "<file>  Dependency grants file (ocap phase 6; forge writes it); overrides MARCH_DEP_GRANTS");
    ("--dump-tir",     Arg.Set dump_tir,     " Print TIR instead of evaluating");
    ("--dump-captures", Arg.Set dump_captures,
     " Typecheck and print every function value's inferred capture set, with the reason for each element (implies --check)");
    ("--dump-role-authority", Arg.Set dump_role_authority,
     " Typecheck and print the effective-authority report per granted protocol role (implies --check)");
    ("--dump-phases",  Arg.Set dump_phases,  " Serialize each IR stage to march-phases/phases.json");
    ("--timings",      Arg.Set do_timings,   " Print per-stage compilation times to stderr");
    ("--emit-llvm",  Arg.Set emit_llvm,   " Emit LLVM IR to <file>.ll");
    ("--debug-info", Arg.Set debug_info,
     " Emit function-level DWARF (DISubprogram per March fn, !march.provenance) and link with -g");
    ("--dump-provenance", Arg.Set dump_provenance,
     " Print the fn-name -> origin provenance table after the TIR pipeline (with --emit-llvm/--compile/--dump-tir)");
    ("--shell",      Arg.String (fun p -> shell_socket := Some p),
     "<socket> A remote shell on the node serving <socket> (its `<reload socket>.shell`): typecheck the program once, then compile each input into a signed fragment the node runs");
    ("--refine-rlimit",
     Arg.Int (fun n ->
         if n <= 0 then raise (Arg.Bad "march: --refine-rlimit wants a positive integer\n")
         else March_refine.Solver.set_rlimit n),
     "<n> The per-query z3 resource limit for refinement proofs (default: the measured one; MARCH_REFINE_RLIMIT also sets it)");
    ("--shell-timeout-ms", Arg.Int (fun n -> shell_timeout_ms := n),
     "<ms> With --shell: how long each input may run on the node (default 10000, max 30000)");
    ("--shell-inputs", Arg.String (fun f -> shell_inputs := Some (In_channel.with_open_bin f In_channel.input_all)),
     "<file> With --shell: read the inputs from <file>, one per line, instead of the terminal");
    ("--shell-force", Arg.Set shell_force,
     " With --shell: run an input that reaches declarations differing from the node's build, if it is read-only (no capability beyond IO.Console/Clock/Random/FileRead, no send/spawn/kill/call/register/setter, no Actor.Debug, no closure from an earlier let); never when a type it reaches differs. The session is marked [skew] and the node audits the input with skew:1");
    ("--dump-impl-hashes", Arg.Set dump_impl_hashes,
     " With --emit-llvm/--compile: write <file>.hashes (symbol, impl_hash, sig_hash, logic_hash per post-TIR def, sorted)");
    ("--compile",    Arg.Set do_compile,  " Compile to native binary via clang");
    ("--jit",        Arg.Set jit_mode,
     " Run the program through the in-process ORC JIT instead of the interpreter (experimental)");
    ("--grant",      Arg.String set_grant_flag,
     "<scopes>  Narrow the program's launch authority for this run, as MARCH_GRANT does (interpreter, --jit, REPL); e.g. --grant 'IO.Console, IO.FileRead(\"/srv/\")'");
    ("--compile-so", Arg.Set compile_so,
     " Compile as a shared library for hot reload patching (no @main, no dispatch init)");
    ("--hot-reload", Arg.String (fun p -> hot_reload_prefix := Some p),
     "<Prefix> Compile modules under <Prefix> with the hot-reload dispatch table");
    ("--signing-pubkey", Arg.Set_string signing_pubkey,
     "<base64>  ed25519 public key to embed for ACTIVATE signature verification (with --hot-reload)");
    ("--ffi-c",      Arg.String (fun f -> ffi_c_files := f :: !ffi_c_files),
                     "<file.c>  Compile+link an FFI shim C source (forge [[ffi]]); repeatable");
    ("--ffi-input",  Arg.String (fun f -> ffi_inputs := f :: !ffi_inputs),
                     "<file>  Extra FFI cache dependency, e.g. a C header (forge [ffi] inputs); repeatable");
    ("--ffi-link",   Arg.String (fun f -> ffi_link_flags := f :: !ffi_link_flags),
                     "<flag>  Extra linker flag for FFI (e.g. -lz); repeatable");
    ("--ffi-so",     Arg.String (fun p -> March_eval.Eval.ffi_shim_so := Some p),
                     "<path.so>  Pre-compiled FFI shim .so to dlopen in interpreter mode");
    ("--args",       Arg.Rest_all (fun l -> prog_args := Some l),
                     " Pass every remaining argument to the program as its argv; must come last");
    ("--check",      Arg.Set do_check,    " Typecheck only — parse, resolve imports, typecheck, then exit (no codegen or eval)");
    ("--protocol-baseline", Arg.String (fun p -> protocol_baselines := p :: !protocol_baselines),
     "<file>  A protocol's previous version (.forge/protocols/<P>.json, from --emit-protocols); `<P>_Msg.compat()` is computed against it. Repeatable");
    ("--protocol-expand", Arg.String (fun spec ->
         match String.index_opt spec ':' with
         | Some i ->
           let p = String.sub spec 0 i and l = String.sub spec (i + 1) (String.length spec - i - 1) in
           March_desugar.Desugar_endpoints.expand_labels := (p, l) :: !March_desugar.Desugar_endpoints.expand_labels
         | None -> Printf.eprintf "error: --protocol-expand wants <Protocol>:<label>, got %s\n" spec; exit 2),
     "<P>:<label>  Build the EXPAND half of a two-deploy protocol change (D21): P's chooser stays on the previous fingerprint and cannot choose <label>. Needs --protocol-baseline. Repeatable");
    ("--emit-protocols", Arg.String (fun d -> emit_protocols_dir := Some d),
     "<dir>  After a clean typecheck, write <dir>/<P>.json for every @[endpoints] protocol: the baseline the next build's --protocol-baseline reads");
    ("--topology",   Arg.String (fun p -> topology_file := Some p),
     "<json>  Read a forge topology digest (.forge/topology.json, schema version 1): check its bindings and caps, and generate `main` when the entry module has none");
    ("--topology-pools", Arg.String (fun s ->
         topology_pools := Some (List.filter (fun x -> x <> "") (List.map String.trim (String.split_on_char ',' s)))),
     "<a,b>  With --topology: the pools this build contains (default: every pool)");
    ("--topology-isolate-foreign", Arg.Set topology_isolate_foreign,
     " With --topology: reject an IO.Foreign role or hook in a pool that is not isolated");
    ("--target-cpu", Arg.Set_string target_cpu,
     "<cpu>  CPU for the C compiler: -march=<cpu> on x86_64 (e.g. native, x86-64-v3, skylake-avx512), -mcpu=<cpu> on arm64 (e.g. native, apple-m1). Default: -msse4.2 on x86_64, the target baseline on arm64. Part of the build-cache key");
    ("--cap-strict", Arg.Set cap_strict, " Treat `needs` as a hard ceiling (the DEFAULT since 2026-08-08; accepted for compatibility and to state the intent explicitly)");
    ("--stdlib-source", Arg.Set stdlib_source, " The entry file(s) are standard-library sources checked under a path outside the resolved stdlib root (e.g. `march --check --stdlib-source stdlib/actor.march` from the repo root): exempt them from the stdlib-only builtin gate. Never inferred from the file name");
    ("--library", Arg.Set library, " The files are a library package's (forge passes it for `type = \"lib\"`): warn (`capture_bare_callback`) on each public function with a bare callback parameter, which its callers could not pass a capturing function");
    ("--no-cap-strict", Arg.Clear cap_strict, " Do not enforce `needs` as a ceiling: allow a module's emitted code to use capabilities it does not declare");
    ("--cap-sandbox", Arg.Set cap_sandbox, " Embed a self-imposed capability sandbox applied at startup (opt-in; macOS Seatbelt / Linux seccomp-bpf)");
    ("--static", Arg.Set static_build, " With --compile: a self-contained executable (Linux: static, musl hosts only; macOS: no library outside /usr/lib and /System)");
    ("--verify-tir", Arg.Set March_tir.Tir_verify.enabled_flag,
     " Check TIR well-formedness after every pass (scoping and references); a finding is an internal compiler error. Same as MARCH_VERIFY_TIR=1");
    ("--disable-pass", Arg.String (fun s ->
         match March_tir.Pass_switch.set
                 (!March_tir.Pass_switch.disabled @ March_tir.Pass_switch.split_list s) with
         | Ok () -> ()
         | Error msg -> Printf.eprintf "march: --disable-pass: %s\n" msg; exit 2),
     "P1,P2  Skip these optional TIR passes (see --list-passes). Same as MARCH_DISABLE_PASS; part of the build-cache key");
    ("--list-passes", Arg.Unit (fun () ->
         List.iter (fun (n, d) -> Printf.printf "%-24s %s\n" n d) March_tir.Pass_switch.known;
         exit 0),
     " List the optional TIR passes --disable-pass and --bisect-pass know");
    ("--bisect-pass", Arg.Set_string bisect_pass_file,
     "FILE  Find the optional TIR passes that make FILE's compiled output differ from the interpreter's (or --expect's)");
    ("--expect", Arg.Set_string bisect_expect,
     "OUT  With --bisect-pass: the expected stdout, instead of running the interpreter");
    ("--reduce", Arg.Set_string reduce_file,
     "FILE  Delta-debug FILE to a smaller program the --oracle still accepts; writes FILE.reduced.march");
    ("--oracle", Arg.Set_string reduce_oracle,
     "CMD  With --reduce: a shell command, exit 0 = still interesting; {} is the candidate's path (appended if absent)");
    ("--verify-tir-rc", Arg.Set March_tir.Tir_verify.rc_flag,
     " Same as --verify-tir, which now includes the reference-count balance check (kept for compatibility; MARCH_VERIFY_TIR_RC=1 likewise). MARCH_VERIFY_TIR_LEAKS=1 additionally reports leaks");
    ("--explain", Arg.String (fun code ->
         print_string (March_errors.Explain.explain code); exit 0),
     "SLUG Print the explanation page for a diagnostic code (the [slug] at the end of an error's first line)");
    ("--check-json", Arg.Set check_json,  " Emit diagnostics as NDJSON to stdout (for tooling such as forge fix); with several files, the first is the entry and every file's diagnostics come from one run");
    ("--fix-verify-source", Arg.String (fun p -> fix_verify_source := Some p),
     "PATH (internal) Read the source text from PATH, keeping the file name given; used to re-check a fix");
    ("--fix-verify-overlay", Arg.String (fun spec ->
         match String.index_opt spec '=' with
         | Some i ->
           Hashtbl.replace March_resolver.Resolver.overlays
             (March_resolver.Resolver.overlay_key (String.sub spec 0 i))
             (String.sub spec (i + 1) (String.length spec - i - 1))
         | None -> raise (Arg.Bad "--fix-verify-overlay takes FILE=PATH")),
     "FILE=PATH (internal) Read module FILE's text from PATH; used to re-check a fix that edits another module");
    ("--no-measure-axioms", Arg.Clear measure_axioms, " Reflect @[measure] functions symbolically instead of axiomatising them (skips datatype/quantifier reasoning and the soundness gate)");
    ("--why-copies", Arg.Set why_copies,
     " Report each place in your code where a function builds a new copy of a value instead of reusing it in place, because the value is used again afterwards; with a fix that reorders when that is safe. Stops before code generation");
    ("--why-copies-json", Arg.Set why_copies_json,
     " --why-copies as NDJSON, the --check-json shape (for tooling and forge fix)");
    ("--report-contracts", Arg.Set report_contracts,
     " With --compile: emit one --check-json-shaped line per function verified allocation-free that should carry @[no_alloc] (consumed by `forge fix --contracts`). Stops before code generation, so no binary is written");
    ("--contract-scope", Arg.Set_string contract_scope,
     "<globs>  Comma-separated module/function globs (e.g. 'Dsp.*,Audio.mix') that --report-contracts considers in scope even without in-place reuse");
    ("--guarantees", Arg.Unit (fun () -> guarantees := true; do_check := true),
     " Typecheck and refinement-check the file, then print one labelled line per actor and protocol (proved, violated, not proved, not checked, checked (compiler), assumed) with what it rests on; changes no verdict");
    ("--validate-projections", Arg.Unit (fun () -> validate_projections := true; do_check := true),
     " Typecheck the file, then check both protocol projectors against Session.Theory.project for every protocol and role (one line each; exit 1 if one disagrees, a compiler bug)");
    ("--refine-report", Arg.Set refine_report,
     " Print a summary of refinement obligations: proved, violated, and skipped by reason (user code and user+stdlib)");
    ("--termination-report", Arg.Set termination_report,
     " Print one line per recursive function of user code with its termination class (structural, Int metric, lexicographic, through a function value, none) and the metric inference finds for an uncertified one; changes no verdict");
    ("--refine-report-sites", Arg.Set refine_report_sites,
     " Print one line per skipped refinement obligation: file:line:col, reason, callee, predicate");
    ("--refine-report-sites=all", Arg.Set refine_report_sites_all,
     " Print one line per refinement obligation of any verdict (proved, skip, violated, trusted): file:line:col, kind, callee, predicate");
    ("--proof-diagnostics", Arg.Unit (fun () -> proof_diagnostics := true; do_check := true),
     " Show failed user proof obligations, their source facts, and a focused recheck command");
    ("--proof-diagnostics-json", Arg.Unit (fun () -> proof_diagnostics_json := true; do_check := true),
     " Emit user proof obligations as NDJSON on stdout, with solver and recheck details");
    ("--recheck-proof", Arg.String (fun id -> recheck_proof := Some id; do_check := true),
     "SELECTOR Run the full entry-file check and focus the proof report on this exact obligation");
    ("--proof-trust-probe", Arg.String (fun ids ->
        proof_trust_probe := true;
        do_check := true;
        March_refinecheck.Proof_trust.set_allowlist (String.split_on_char ',' ids)),
     "IDS (internal) Recheck with only the selected trusted proof declarations available");
    ("--emit-lemma-manifest",
     Arg.Unit (fun () -> emit_lemma_manifest := true; March_refinecheck.Refine_check.manifest_off := true),
     " Prove every stdlib lemma (ignoring stdlib/lemmas.verified) and print the manifest of those that proved (scripts/gen-lemma-manifest.sh)");
    ("--reflect-deps", Arg.Set reflect_deps,
     " Print the D17 logic hash of every reflected user function (reflect-def) and of every reflected function a stage-2 query of the check unfolded (reflect-dep), and the contract hash of every user function (reflect-cdef) and of every function of another user file the file reaches through calls (reflect-cdep); changes no verdict");
    ("--reflect-parity", Arg.Set reflect_parity,
     " Compare each reflected user function's logic definition with the interpreter on generated inputs (boundary Ints included); exit 1 on a mismatch or an interpreter failure");
    ("--lemma-test", Arg.Set lemma_test,
     " Evaluate each lemma's theorem on generated inputs: an unproved lemma in the interpreter (a property test: exit 1 on a counterexample), an admitted one in the interpreter and a compiled program (exit 1 if it is false in either: a compiler or runtime bug)");
    ("--law-coverage-core", Arg.Unit (fun () -> law_coverage := true; law_coverage_core := true),
     " Include each checked function's core AST in the JSON law inventory");
    ("--law-coverage-json", Arg.Unit (fun () -> law_coverage := true; law_coverage_json := true),
     " As --law-coverage, one JSON object per function on stdout");
    ("--law-strength", Arg.Unit (fun () -> law_coverage := true; law_strength := true),
     " With --law-coverage, the body edits each covered function's laws still accept (MARCH_LAW_STRENGTH_MS budget per function, default 5000)");
    ("--law-coverage-stdlib", Arg.Unit (fun () -> law_coverage := true; law_coverage_stdlib := true),
     " Report law coverage for the loaded standard library, excluding user code and proof-only functions");
    ("--law-coverage-all", Arg.Unit (fun () -> law_coverage := true; law_coverage_all := true),
     " As --law-coverage, for every user file the check loaded, not only the entry file");
    ("--law-coverage", Arg.Set law_coverage,
     " Print, per user module, which pure (reflected) functions an admitted law's theorem calls, which only unproved laws do, and which none; changes no verdict");
    ("--reflect-report", Arg.Set reflect_report,
     " Print one line per user function: reflected (its body usable in predicates, from phase 1 of reflection) or the first rule that blocks it; changes no verdict");
    ("--refine-audit", Arg.Set refine_audit,
     " Print every declared refinement the checker never enforces or only warns about, plus bucket counts (user code and user+stdlib); changes no verdict");
    ("--refine-suggest", Arg.String (fun s -> refine_suggest_target := Some s),
     "<fn>  Propose the parameter refinement that discharges what <fn>'s body leaves unproven");
    ("--refine-suggest-all", Arg.Set refine_suggest_all,
     " Propose parameter refinements for every function in user code that has unproven obligations");
    ("--refine-suggest-json", Arg.Set refine_suggest_json,
     " Emit --refine-suggest results as JSON on stdout (for tooling such as forge refine)");
    ("--refine-suggest-post", Arg.String (fun s -> refine_suggest_post := Some s),
     "<fn>  Propose the return refinement that lets <fn>'s callers discharge their obligations");
    ("--refine-suggest-post-all", Arg.Set refine_suggest_post_all,
     " Propose return refinements for every function in user code whose callers have unproven obligations");
    ("--refine-infer", Arg.Set refine_infer,
     " Propose every refinement the checker can verify (scalar, element, relational, abstract, accumulator, termination metric), module-wide");
    ("--refine-infer-json", Arg.Set refine_infer_json, " Emit --refine-infer results as JSON v1 on stdout");
    ("--refine-infer-kinds", Arg.String (fun s -> refine_infer_kinds := Some s),
     "<k1,..,k7,decreases,lemma>  Restrict --refine-infer to these candidate kinds (decreases: termination metrics; lemma: lemma calls)");
    ("--refine-infer-budget", Arg.Set_int refine_infer_budget, "<N>  Global probe budget for --refine-infer (default 3000)");
    ("--refine-infer-stdlib", Arg.Set refine_infer_stdlib, " Let --refine-infer also target stdlib functions");
    ("--refine-infer-module", Arg.String (fun m -> refine_infer_modules := !refine_infer_modules @ [ m ]),
     "<M>  Let --refine-infer target only module M's file (stdlib or not; repeatable): one bounded run per module of a stdlib sweep");
    ("--allow-caller-violations", Arg.Set allow_caller_violations,
     " Let --refine-infer propose a precondition that turns an existing caller into a violation");
    ("--refine-infer-apply", Arg.Set refine_infer_apply,
     " With --refine-infer: write the proposals into the source, then re-check (reverts everything if the result differs from the prediction)");
    ("--refine-infer-diff", Arg.Set refine_infer_diff, " With --refine-infer: print the edits as a diff without writing");
    ("--apply-public", Arg.Set apply_public, " With --apply: also apply proposals on public functions with no in-unit callers");
    ("--refine-suggest-budget", Arg.Set_int refine_suggest_budget,
     "<N>  Cap the hypothesis re-checks --refine-suggest may spend per function (default 200)");
    ("--test",       Arg.Set do_test,     " Compile test blocks into a standalone test-runner binary (use with --compile, or --target js for a test-runner .mjs)");
    ("--emit-io-ops", Arg.Set emit_io_ops, " Print the generated per-IO-capability dictionary module (stdlib/io_ops.march) and exit");
    ("--target",     Arg.Set_string target_str,  "<target>  Compilation target: native, wasm64-wasi, wasm32-wasi, wasm32-unknown-unknown");
    ("--wasm-tracing-heap", Arg.Set wasm_tracing_heap,
     " Use the host-driven tracing heap with --target wasm32-unknown-unknown");
    ("-o",           Arg.Set_string output_file, "<file>  Output binary name (with --compile)");
    ("--no-opt",    Arg.Clear opt_enabled,  " Skip TIR optimization passes");
    ("--fast-math",  Arg.Set fast_math,  " Emit 'fast' on all FP LLVM instructions");
    ("--rc-trace",   Arg.Set rc_trace,   " Name the call site of every refcount/alloc/free in MARCH_TRACE_GC=1 traces (scripts/gc-trace-report.py); same as MARCH_RC_TRACE=1");
    ("--pin-main",
     Arg.Unit (fun () -> March_tir.Llvm_toplevel.pin_main := true),
     " pin `main` to the process main thread (Cocoa/GLFW need it); bakes in\n\
     \      what MARCH_PIN_MAIN=1 does at run time, so a double-clickable app\n\
     \      does not depend on the environment");
    ("--pmap-threshold", Arg.Set_int pmap_threshold, "<N>  List.pmap/pfilter/preduce fall back to sequential below N elements (default 1024)");
    ("--opt",        Arg.Set_int opt_level, "<N>  Optimization level passed to clang (0-3); default 0, or 2 with --release");
    ("--release",    Arg.Set release,       " Optimised build: clang -O2 (a plain --compile is a fast-compiling -O0 dev build; --opt N overrides both)");
    ("--debug",     Arg.Set debug_mode,     " Enable time-travel debugger (simple mode)");
    ("--debug-tui", Arg.Set debug_tui_mode, " Enable time-travel debugger (TUI mode)");
    ("--fmt",       Arg.Set do_fmt,         " Format source file in-place before compiling");
    ("--js-int-check", Arg.Set js_int_check, " (JS) Throw when an Int + - * result leaves ±(2^53 - 1), naming the function (finds code that needs more than 53 bits)");
    ("--no-copy-runtime", Arg.Set no_copy_runtime, " (JS) Skip auto-copy of march_runtime.mjs / march_dom.mjs (for build tools that manage them)");
    ("--check-migration", Arg.Set check_migration,
     " Verify migrate_state soundness via SMT (requires --prior-schema and --new-schema)");
    ("--prior-schema", Arg.Set_string prior_schema_path,
     "<path>  Prior .schemas.json for --check-migration");
    ("--new-schema", Arg.Set_string new_schema_path,
     "<path>  New .schemas.json for --check-migration");
    ("--hcr-baseline", Arg.Set_string hcr_baseline_path,
     "<path>  The deployed build's .schemas.json: its contracts are hypotheses for this build's migrate_state/migrate_msg (default: forge's .march/<name>_hot.so.schemas.json.prev)");
    ("--accept-unproved",
     Arg.String (fun s ->
         accept_unproved := !accept_unproved @ List.filter (( <> ) "") (String.split_on_char ',' s)),
     "<Actor.law,...>  Let --check-migration pass these deploy-gate laws unproved (a counterexample still fails)");
    ("--hcr-drop",
     Arg.String (fun s ->
         let module D = March_desugar.Desugar_migrate_derive in
         D.consented_drops := !D.consented_drops @ List.filter (( <> ) "") (String.split_on_char ',' s)),
     "<Actor.field,...>  Let a derived migrate_state drop these removed state fields (forge deploy hot --drop); recorded in the image's schemas, which the server audits");
    ("--emit-core-ast", Arg.String (fun f -> emit_core_ast_file := Some f),
     " <file.march>  Emit desugared core AST + verdict + diagnostics as JSON to stdout");
  ] in
  (* Tail-recursion-modulo-cons always runs; there is no flag or env var
     to turn it off (--trmc/--no-trmc removed 2026-09-22, MARCH_NO_TRMC
     2026-09-21).  The stdlib's list producers depend on it to be loops:
     specs/todos/2026-09-09-rewrite-stdlib-list-producers-into-natural-style.md.
     A leftover MARCH_TRMC=1 in the environment is simply ignored. *)
  (* `march query <sub> ...` (A7): peel the query's own arguments and run the
     normal compile path on the rest, stopping at the answer point. *)
  if Array.length argv >= 2 && argv.(1) = "query" then begin
    let module Q = March_query.Query in
    match Q.parse_args (List.tl (List.tl (Array.to_list argv))) with
    | Error msg -> prerr_string msg; exit 2
    | Ok (r, rest) ->
      query_req := Some r;
      query_argv := Some (Array.of_list (argv.(0) :: rest));
      if Q.is_cache_query r.Q.sub then do_compile := true else emit_llvm := true;
      if r.Q.sub = Q.Verify then March_tir.Tir_verify.enabled_flag := true;
      query_collector := Some (Q.Collector.create
          (* fn keeps NAME and its derived functions; origin and the edge
             queries keep NAME alone, to say where it went if the final IR
             has no NAME. *)
          (match r.Q.sub with
           | Q.Fn -> Q.Collector.matching r.Q.arg
           | Q.Origin | Q.Callers | Q.Callees -> String.equal r.Q.arg
           | _ -> fun _ -> false))
  end;
  let add_input f = files := f :: !files in
  (match !query_argv with
   | Some a ->
     (try Arg.parse_argv ~current:(ref 0) a specs add_input
            "Usage: march query <sub> [NAME] FILE [options]"
      with Arg.Bad m -> prerr_string m; exit 2 | Arg.Help m -> print_string m; exit 0)
   | None ->
     Arg.parse specs add_input "Usage: march [options] [file.march]");
  (* Once, before any pass runs: a module is never numbered half each way. *)
  March_tir.Tir_names.fn_local_counters := fn_local_counters_requested ();
  let proof_report = !proof_diagnostics || !proof_diagnostics_json || !recheck_proof <> None in
  if proof_report || !proof_trust_probe then begin
    if List.length !files <> 1 || !check_json || !do_compile then begin
      prerr_endline "march: proof diagnostics require one entry file in --check mode";
      exit 2
    end;
    if proof_report && !proof_trust_probe then begin
      prerr_endline "march: a proof trust probe cannot request a proof report";
      exit 2
    end;
    March_refine.Solver.proof_diagnostics := proof_report
  end;
  install_dep_grants ?flag:!dep_grants_flag ();
  (match March_tir.Pass_switch.disabled with
   | { contents = [] } ->
     (match March_tir.Pass_switch.of_env () with
      | Ok () -> ()
      | Error msg -> Printf.eprintf "march: MARCH_DISABLE_PASS: %s\n" msg; exit 2)
   | _ -> ());
  if !bisect_pass_file <> "" then
    exit (Pass_tools.bisect ~file:!bisect_pass_file
            ~expect:(if !bisect_expect = "" then None else Some !bisect_expect)
            ~extra:(if !opt_enabled then [] else [ "--no-opt" ]));
  if !reduce_file <> "" then begin
    if !reduce_oracle = "" then begin
      prerr_endline "march: --reduce needs --oracle CMD (exit 0 = the candidate is still interesting)";
      exit 2
    end;
    exit (Pass_tools.reduce ~file:!reduce_file ~oracle:!reduce_oracle)
  end;
  March_tir.Llvm_toplevel.debug_info := !debug_info;
  if !wasm_tracing_heap && parse_target !target_str <> March_tir.Llvm_emit.Wasm32Unknown then begin
    prerr_endline "march: --wasm-tracing-heap requires --target wasm32-unknown-unknown";
    exit 2
  end;
  (* --target js implies --compile (skip JIT, emit .mjs) *)
  if !target_str = "js" || !target_str = "javascript" then do_compile := true;
  (* --why-copies runs the compile pipeline through Perceus and stops before
     code generation (like --report-contracts), so it implies --compile. *)
  if !why_copies || !why_copies_json then do_compile := true;
  (* --dump-role-authority is a report the typechecker prints; nothing runs. *)
  if !dump_role_authority then do_check := true;
  if !dump_captures then do_check := true;
  (* Propagate --pmap-threshold to the interpreter (codegen reads it via
     emit_module's ~pmap_threshold argument below). *)
  (* --emit-io-ops regenerates stdlib/io_ops.march from builtin_cap_table; the
     drift test diffs the committed file against a fresh render. *)
  if !emit_io_ops then begin
    print_string (March_typecheck.Io_ops_gen.render ());
    exit 0
  end;
  if Sys.getenv_opt "MARCH_DUMP_CAP_DISPATCH" = Some "1" then begin
    print_string (March_typecheck.Io_ops_gen.dispatch_wrappers_source ());
    exit 0
  end;
  (* A non-positive cutoff is not a slower setting, it is a broken one:
     `--pmap-threshold 0` makes `List.pmap` hang rather than fall back to the
     sequential path.  Rejecting it here is also what makes the checker's
     `pmap_threshold() : {Int | _ > 0}` contract TRUE BY CONSTRUCTION rather
     than assumed — this flag is the value's only producer, so the contract is
     enforced at the boundary (see [Refine_encode.builtin_ret_refinements]). *)
  if !pmap_threshold < 1 then begin
    Printf.eprintf
      "march: --pmap-threshold must be at least 1 (got %d); it is the element \
       count below which List.pmap/pfilter/preduce run sequentially\n"
      !pmap_threshold;
    exit 1
  end;
  March_eval.Eval.pmap_threshold_value := !pmap_threshold;
  (* Propagate --test to the typechecker's build-mode flag.  [cap_impl] on an
     IO capability (mocking an IO effect) is admitted only in a test build; see
     [Typecheck_env.test_build] and [check_cap_impl_sites]. *)
  March_typecheck.Typecheck.test_build := cap_mocking ();
  if cap_mocking () then enable_test_build ();
  (* --emit-core-ast takes its target file as its own flag argument (not a
     positional file), so route it into the normal [f] :: compile dispatch
     below rather than falling through to the REPL branch. *)
  (match !emit_core_ast_file with
   | Some f when !files = [] -> files := [f]
   | Some _ ->
     Printf.eprintf "march: --emit-core-ast takes exactly one file (its own argument); do not also pass a positional file\n";
     exit 1
   | None -> ());
  (* An input file whose name starts with `<` would carry a generated-code
     span tag (`<control>`, `<topology>`, `<none>`); the control wiring's tag
     may name @[stdlib_internal] functions, so such a name is refused rather
     than trusted. Checked here, after every way a file reaches [files]
     (positional, `march query`, --emit-core-ast). *)
  List.iter (fun f ->
      let b = Filename.basename f in
      if String.length b > 0 && b.[0] = '<' then begin
        Printf.eprintf "march: input file name %S starts with `<`, which is reserved for compiler-generated code\n" f;
        exit 2
      end) !files;
  match !files with
  | []  ->
    (* Same FFI wiring as every other interpreter entry point, so a REPL
       started with --ffi-c can resolve extern symbols too. *)
    setup_interpreter_ffi ();
    let runtime_so = ensure_runtime_so () in
    let jit_ctx = March_jit.Repl_jit.create ~runtime_so
      ~extra_libs:(Option.to_list !March_eval.Eval.ffi_shim_so) () in
    Fun.protect
      ~finally:(fun () -> March_jit.Repl_jit.cleanup jit_ctx)
      (fun () ->
        March_repl.Repl.run ~stdlib_decls:(load_stdlib ()) ~jit_ctx:(Some jit_ctx) ())
  | [f] ->
    (* --args makes the program's argv explicit; leaving [program_argv] as None
       preserves the historical behaviour (the compiler's own Sys.argv) for
       every caller that does not pass it.  Inert under --compile/--check,
       where argv comes from the executed binary or is never read. *)
    (match !prog_args with
     | Some args -> March_eval.Eval.program_argv := Some (f :: args)
     | None -> ());
    compile f
  | _ :: _ :: _ when !check_json && !fix_verify_source = None ->
    let all = List.rev !files in
    check_json_files := all;
    compile (List.hd all)
  | _   -> Printf.eprintf "Usage: march [options] [file.march]\n"; exit 1
