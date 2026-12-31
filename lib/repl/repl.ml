(** March REPL v2 — full TUI main loop.
    Dispatches to run_tui (notty two-pane) or run_simple (plain text)
    depending on whether stdin/stdout are a terminal. *)

type debug_hooks = {
  dh_back       : int -> int;
  dh_forward    : int -> int;
  dh_goto       : int -> int;
  dh_where      : unit -> string list;
  dh_stack      : unit -> string list;
  dh_trace      : int -> string list;
  dh_diff       : int -> string list -> string list;
  dh_find       : (March_eval.Eval.env -> bool) -> int option;
  dh_replay     : March_eval.Eval.env -> March_eval.Eval.value option;
  dh_frame_env  : unit -> March_eval.Eval.env option;
  dh_actors     : unit -> string list;
  dh_actor      : int -> int option -> string list;
  dh_save_trace : string -> (unit, string) result;
  dh_load_trace : string -> (unit, string) result;
}

open Notty

type comp_state = CompOff | CompOn of { items: string list; sel: int }

(** Build the input line image with a block cursor at position [cur].
    Uses plain text rendering (no syntax highlight). [cur] and the buffer
    are both byte-based (ASCII), so cursor placement is correct for ASCII
    input; multi-byte UTF-8 characters may show a garbled cursor glyph. *)
(* ocap phase 1: a capability operation used for its effect (`println("hi")`)
   returns [Ok(())] of type [Result((), CapError)]; echoing that after every
   line would be noise, so the REPL stays quiet for it as it does for [()]. A
   refusal still echoes. *)
let quiet_cap_ok (ty_str : string) (value_str : string) : bool =
  ty_str = "Result((), CapError)" && value_str = "Ok(())"

let make_input_img s cur =
  let n = String.length s in
  let left  = String.sub s 0 cur in
  let cur_c = if cur < n then String.make 1 s.[cur] else " " in
  let right = if cur < n then String.sub s (cur+1) (n - cur - 1) else "" in
  I.(Highlight.highlight left
     <|> string A.(bg white ++ fg black) cur_c
     <|> Highlight.highlight right)

(* `cap no_alloc` / @[no_alloc] are judged on lowered TIR, which the REPL
   never builds for a declaration: say so once per declaration that carries
   an obligation rather than accept it silently. *)
let report_no_alloc_unchecked ctx (d : March_ast.Ast.decl) =
  let m = { March_ast.Ast.mod_name = { txt = "Repl"; span = March_ast.Ast.dummy_span };
            mod_decls = [d] } in
  match March_tir.Alloc_contract.interpreter_hint (March_tir.Alloc_contract.collect m) with
  | Some h -> March_errors.Errors.report ctx h
  | None -> ()

(** Parse one line of REPL input.  A syntax error is rendered and handed to
    [report] (stderr in the plain REPL, the output pane in the TUI) and the
    result is [None].  A lexer error is re-raised as [Lexer_error] instead:
    the read loop's own handler prints it and resets the input buffer. *)
let repl_input_number = ref 0

let parse_repl_input ~report src =
  (* The type map outlives an input. A later line must not overwrite the
     resolved types of a named Vault call inside an earlier definition. *)
  incr repl_input_number;
  let filename = Printf.sprintf "<repl-%d>" !repl_input_number in
  match March_parser.Parse.repl_input ~filename src with
  | Ok input -> Some input
  | Error diags ->
    List.iter (fun (d : March_errors.Errors.diagnostic) ->
      if d.code = March_parser.Parse.code_lex_error then
        raise (March_lexer.Lexer.Lexer_error d.message)
      else report (March_errors.Errors.render_diagnostic ~src d)) diags;
    None

let history_path () =
  match Sys.getenv_opt "MARCH_HISTORY_FILE" with
  | Some p -> p
  | None   -> Filename.concat (Sys.getenv "HOME") ".march_history"

let history_size () =
  match Sys.getenv_opt "MARCH_HISTORY_SIZE" with
  | Some s -> (try int_of_string s with _ -> 1000)
  | None   -> 1000

(** Build scope panel entries from eval env + typecheck env.
    [baseline_env] is the env after stdlib loading — names present there are hidden. *)
let user_scope eval_env tc_env result_h ~baseline_env =
  let baseline_set = Hashtbl.create 64 in
  List.iter (fun (name, _) -> Hashtbl.replace baseline_set name ()) baseline_env;
  let seen = Hashtbl.create 16 in
  let scope = List.filter_map (fun (name, v) ->
    if Hashtbl.mem baseline_set name
    || name = "v"
    || (String.length name > 0 && name.[0] = '_')
    || Hashtbl.mem seen name
    || (match v with March_eval.Eval.VBuiltin (n, _) ->
          let is_rec = String.length n >= 5 && String.sub n 0 5 = "<rec:" in
          not is_rec
        | _ -> false)
    then None
    else begin
      Hashtbl.add seen name ();
      let vs = March_eval.Eval.value_to_string v in
      let ty_str =
        match March_typecheck.Typecheck.StrMap.find_opt name tc_env.March_typecheck.Typecheck.vars with
        | None -> "?"
        | Some scheme ->
          let ty = March_typecheck.Typecheck.instantiate
            tc_env.March_typecheck.Typecheck.level tc_env scheme in
          March_typecheck.Typecheck.pp_ty (March_typecheck.Typecheck.repr ty)
      in
      Some Tui.{ name; type_str = ty_str; val_str = vs }
    end
  ) eval_env in
  let result_latest = match Result_vars.get result_h 0 with
    | None       -> None
    | Some entry -> Some (entry.Result_vars.type_str, entry.Result_vars.val_str)
  in
  (scope, result_latest)

(* Load a list of pre-desugared declarations into the eval/typecheck envs silently. *)
(** The impls declared in the [DMod]s of [decls] (nested ones too),
    registered in [tc_env] as [check_module]'s pass 1 registers them for a
    whole program: [check_decl] of a [DMod] exports its names, types and
    ctors but keeps its impls in the module's inner env.  Used for the
    stdlib below, and for a module the REPL loads from a file once it has
    checked (a library module's `impl Show(T)`, say), so a later input can
    dispatch to it. *)
let rec register_module_impls ?(prefix = "") tc_env (decls : March_ast.Ast.decl list) =
  let open March_ast.Ast in
  List.fold_left (fun env d ->
    match d with
    | DMod (mname, _, inner, _) ->
      let qprefix = if prefix = "" then mname.txt else prefix ^ "." ^ mname.txt in
      let env = List.fold_left (fun e d -> match d with
          | DImpl (idef, _) ->
            March_typecheck.Typecheck.register_impl_shape e idef ~decl_module:mname.txt
          (* The module's interfaces, bare (`Greet`) and qualified, with their
             methods, as [check_module]'s pre-pass binds them for a whole
             program: [check_decl] of the [DMod] keeps them in the module's
             inner env, so an `impl Greet(Mine)` in a file the REPL loads,
             of an interface a MARCH_LIB_PATH module declares, was
             `unknown_interface` (2026-11-23-repl-preload-lib-interface-impl). *)
          | DInterface (idef, _) ->
            let e = March_typecheck.Typecheck.prebind_interface_decl ~prefix:qprefix idef e in
            (* [prebind_interface_decl] binds the methods only when the
               qualified `Mod.Iface.method` is still unbound, and the [DMod]'s
               [check_decl] has already exported it; so bind a missing bare
               `method` from it here, as the whole-program pre-pass has. *)
            let module SM = March_typecheck.Typecheck.StrMap in
            List.fold_left (fun (e : March_typecheck.Typecheck.env) (m : method_decl) ->
                let q = qprefix ^ "." ^ idef.iface_name.txt ^ "." ^ m.md_name.txt in
                match SM.find_opt q e.vars with
                | Some sch when not (SM.mem m.md_name.txt e.vars) ->
                  { e with vars = SM.add m.md_name.txt sch e.vars }
                | _ -> e)
              e idef.iface_methods
          | _ -> e) env inner in
      register_module_impls ~prefix:qprefix env
        (List.filter (function DMod _ -> true | _ -> false) inner)
    | _ -> env
  ) tc_env decls

(** Pre-register all DType definitions found inside stdlib DMod declarations.
    Without this pass, circular type dependencies between stdlib modules
    (e.g. http_server.march uses WsSocket from websocket.march, and vice versa)
    cause both modules to fail incremental typecheck and silently drop all their
    runtime bindings from the REPL environment.  By registering every variant
    type and its constructors up-front, each subsequent check_decl call sees a
    complete type environment regardless of module load order. *)
let preregister_stdlib_types tc_env (stdlib_decls : March_ast.Ast.decl list) =
  let open March_ast.Ast in
  let open March_typecheck.Typecheck in
  let rec add_from env decls =
    List.fold_left (fun env d ->
      match d with
      | DMod (_, _, inner, _) -> add_from env inner
      | DTransitions _ -> env
      | DType (_, name, params, TDVariant variants, _)
      | DAlwaysLinearType (_, _, name, params, TDVariant variants, _) ->
        let arity      = List.length params in
        let param_names = List.map (fun (p : name) -> p.txt) params in
        let env1 = { env with types = StrMap.add name.txt arity env.types } in
        List.fold_left (fun e (v : variant) ->
          let ci = { ci_type = name.txt; ci_params = param_names;
                     ci_arg_tys = v.var_args; ci_module = ""; ci_vis = v.var_vis;
                     ci_is_actor_msg = false; ci_reply = None } in
          { e with ctors = March_typecheck.Typecheck.add_ctor v.var_name.txt ci e.ctors }
        ) env1 variants
      | DType (_, name, params, _, _)
      | DAlwaysLinearType (_, _, name, params, _, _) ->
        let arity = List.length params in
        { env with types = StrMap.add name.txt arity env.types }
      | _ -> env
    ) env decls
  in
  (* Every stdlib [impl], registered up front as [check_module]'s pass 1 does
     for a whole program.  The REPL folds [check_decl] over the stdlib one
     module at a time, and a [DMod]'s own impls stay in that module's inner
     env ([check_decl] exports its names, types and ctors, not its impls), so
     without this the REPL knew no stdlib impl at all: `Some(1) == Some(1)`,
     `[1] == [1]` and `Ok(1) == Ok(1)` were "does not implement interface
     `Eq`" (2026-11-18, specs/progress/2026-11-18-native-repl-quirks.md).
     After the types, which [register_impl_shape] consults to name an impl
     head's declaring module. *)
  register_module_impls (add_from tc_env stdlib_decls) stdlib_decls

let load_decls_into_env env tc_env decls =
  let (env_final, tc_final) = List.fold_left (fun (e, tc) decl ->
    let ctx = March_errors.Errors.create () in
    let tc' = March_typecheck.Typecheck.check_decl { tc with errors = ctx } decl in
    (* Always use tc' even when typecheck produces errors: stdlib modules that
       call unregistered C builtins (http_server_listen, ws_recv, etc.) fail
       the check, but tc' still contains the public function types that were
       successfully inferred (e.g. HttpServer.new, HttpServer.plug).  Falling
       back to tc on error would silently drop all of those from the REPL env. *)
    (* Always eval_decl even if typecheck fails: stdlib is known-good, and the
       eval path is purely structural (no type info needed at runtime).  This
       ensures modules with circular type deps (e.g. HttpServer ↔ WebSocket)
       still populate the eval environment and remain callable in the REPL. *)
    let e' = (try March_eval.Eval.eval_decl e decl with _ -> e) in
    (e', { tc' with errors = March_errors.Errors.create () })
  ) (env, tc_env) decls in
  March_eval.Eval.install_global_tail env_final;
  (env_final, tc_final)

(** Run only eval_decl for each stdlib module (skip typechecking).
    Used when the typecheck env is loaded from cache. *)
let eval_decls_only env decls =
  let env_final = List.fold_left (fun e decl ->
    (try March_eval.Eval.eval_decl e decl with _ -> e)
  ) env decls in
  March_eval.Eval.install_global_tail env_final;
  env_final

(** Try to load a cached typecheck env.  Returns Some tc_env on hit. *)
(* The compiler's own identity, part of every marshalled cache key below.
   These blobs are Marshals of the typecheck env record; keying on stdlib
   SOURCE alone means a field added to that record still hits the cache, and
   unmarshalling a stale blob at the wrong shape is undefined behaviour —
   observed as a SIGSEGV on every input, with no diagnostic to point at it. *)
let cache_build_id () =
  String.sub (Lazy.force March_cas.Cas.compiler_identity) 0 12

(** Remove `<name>.<pid>.tmp` scratch files in [dir] whose owning pid is gone.

    Every writer in this cache dir stages through a pid-suffixed temp and
    renames; a writer that dies — or, as [save_cached_tc_env] did on every
    single REPL start, raises — between the two leaves the temp behind.  Same sweep-by-liveness
    shape as [March_jit.Repl_jit.create]'s per-pid tmp dirs.  Never raises:
    cache upkeep must not be able to stop a REPL from starting. *)
let sweep_stale_cache_tmps cache_dir =
  let self = Unix.getpid () in
  try
    Array.iter (fun entry ->
      if Filename.check_suffix entry ".tmp" then begin
        (* "<name>.<pid>.tmp": ".<pid>" is the extension of the chopped name. *)
        let ext = Filename.extension (Filename.chop_suffix entry ".tmp") in
        let pid =
          if ext = "" then None
          else int_of_string_opt (String.sub ext 1 (String.length ext - 1)) in
        match pid with
        | Some pid when pid <> self ->
          let alive =
            try Unix.kill pid 0; true
            with Unix.Unix_error (Unix.ESRCH, _, _) -> false
               | Unix.Unix_error _ -> true (* EPERM etc: assume alive *)
          in
          if not alive then
            (try Sys.remove (Filename.concat cache_dir entry) with _ -> ())
        | _ -> ()
      end
    ) (Sys.readdir cache_dir)
  with _ -> ()

let load_cached_tc_env ~content_hash ~type_map =
  let home = (try Sys.getenv "HOME" with Not_found -> ".") in
  let cache_dir = Filename.concat home ".cache/march" in
  sweep_stale_cache_tmps cache_dir;
  let short_hash = String.sub content_hash 0 16 in
  let cache_path = Filename.concat cache_dir
    ("stdlib_tcenv_" ^ cache_build_id () ^ "_" ^ short_hash ^ ".bin") in
  try
    if Sys.file_exists cache_path then begin
      let ic = open_in_bin cache_path in
      let (cached_tc : March_typecheck.Typecheck.env) = Marshal.from_channel ic in
      let (cached_tm : (March_ast.Ast.span * March_typecheck.Typecheck.ty) list) =
        Marshal.from_channel ic in
      close_in ic;
      (* Restore type_map entries into the shared hashtable *)
      List.iter (fun (k, v) -> Hashtbl.replace type_map k v) cached_tm;
      (* Replace errors and type_map with fresh/live ones *)
      Some { cached_tc with
        March_typecheck.Typecheck.errors = March_errors.Errors.create ();
        type_map }
    end else None
  with _ -> None

(** Drop the fields of a typecheck env that [Marshal] cannot represent.

    [import_tracker]'s entries carry an [ie_matches : string -> bool] closure,
    so marshalling an env that has ANY import entry raises
    [Invalid_argument "output_value: functional value"] — and after a stdlib
    fold every env has some.  That is what silently defeated this cache: the
    save raised on every REPL start, so the REPL re-typechecked the whole
    stdlib every time and left a zero-byte temp file behind each launch.

    Dropping the tracker (and its parallel index) is sound here for the same
    reason [Lsp.Typecheck_cache.derive] does it: both fields exist only to
    report unused-import warnings for the decls that populated them, and
    nothing reports those for stdlib.  Imports the user types AT the REPL are
    registered on the live env afterwards either way. *)
let marshalable_tc_env (tc_env : March_typecheck.Typecheck.env) =
  { tc_env with
    March_typecheck.Typecheck.import_tracker = ref [];
    import_idx = March_typecheck.Typecheck.make_import_index () }

(** Save the typecheck env to cache. *)
let save_cached_tc_env ~content_hash tc_env =
  let home = (try Sys.getenv "HOME" with Not_found -> ".") in
  let cache_dir = Filename.concat home ".cache/march" in
  let short_hash = String.sub content_hash 0 16 in
  let cache_path = Filename.concat cache_dir
    ("stdlib_tcenv_" ^ cache_build_id () ^ "_" ^ short_hash ^ ".bin") in
  (try
    (try Unix.mkdir cache_dir 0o755
     with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
    (* Write-to-temp + rename: the cache dir is shared across concurrent
       sessions; a reader must never see a half-written Marshal blob.
       [Fun.protect] unlinks the temp on failure — without it a raising save
       leaks one orphan per launch, which is how the failure below accumulated
       1,132 zero-byte files before anyone read the directory. *)
    let tmp = Printf.sprintf "%s.%d.tmp" cache_path (Unix.getpid ()) in
    let oc = open_out_bin tmp in
    Fun.protect
      ~finally:(fun () ->
        (try close_out oc with _ -> ());
        if Sys.file_exists tmp then (try Sys.remove tmp with _ -> ()))
      (fun () ->
        Marshal.to_channel oc (marshalable_tc_env tc_env) [];
        (* Save type_map as association list (Hashtbl isn't stable across runs) *)
        let tm_list = Hashtbl.fold (fun k v acc -> (k, v) :: acc)
          tc_env.March_typecheck.Typecheck.type_map [] in
        Marshal.to_channel oc tm_list [];
        close_out oc;
        Sys.rename tmp cache_path)
  with e ->
    (* Loud: a silently failing cache costs a full stdlib typecheck on every
       single REPL start, and looks like nothing at all. *)
    Printf.eprintf
      "[warn] could not save the stdlib typecheck cache (%s); the REPL will \
       re-typecheck the stdlib on every start\n%!"
      (Printexc.to_string e))

(** Compute a content hash of stdlib decls using MD5 of their marshalled form.
    Stable within a binary build — changes whenever stdlib source changes. *)
let stdlib_content_hash (stdlib_decls : March_ast.Ast.decl list) : string =
  let bytes = Marshal.to_string stdlib_decls [] in
  Digest.to_hex (Digest.string bytes)

(** Precompile the stdlib to a cached .so via the JIT context.
    Uses a source-level content hash so cache hits skip TIR lowering entirely.
    Non-fatal: any error is silently swallowed so the REPL always starts.
    [content_hash] is [stdlib_content_hash stdlib_decls] when the caller
    already has it: the hash marshals the whole stdlib AST (~0.17 s), and a
    REPL start computed it twice. *)
let maybe_precompile_stdlib ?content_hash jit_ctx ~stdlib_decls
    ~(type_map : (March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t) =
  match jit_ctx with
  | None -> ()
  | Some jit ->
    let content_hash = match content_hash with
      | Some h -> h
      | None -> stdlib_content_hash stdlib_decls in
    (* A cold cache checks the stdlib here, after the program's own check. *)
    March_ast.Json_dispatch.isolated @@ fun () ->
    March_typecheck.Typecheck_nominal.isolated (fun () ->
        March_jit.Repl_jit.precompile_stdlib jit
          ~content_hash ~stdlib_decls ~type_map)

(** Wrap a REPL expression in a synthetic module for TIR lowering.
    The expression becomes the body of fn main() -> expr.
    Does NOT include stdlib_decls — the JIT uses incremental typecheck
    and passes stdlib_context to lower_module separately. *)
let wrap_expr_as_module ?ret_ty
    (e : March_ast.Ast.expr) : March_ast.Ast.module_ =
  let s = March_ast.Ast.dummy_span in
  let main_clause = {
    March_ast.Ast.fc_params = [];
    fc_guard = None;
    fc_body = e;
    fc_span = s;
    fc_params_span = s;
  } in
  let main_def = {
    March_ast.Ast.fn_name = { txt = "main"; span = s };
    fn_vis = March_ast.Ast.Public;
    fn_doc = None;
    fn_attrs = [];
    fn_ret_ty = ret_ty;
    fn_clauses = [main_clause];
    fn_bounds = []; fn_attr_args = []; fn_needs = None;
  } in
  let main_decl = March_ast.Ast.DFn (main_def, s) in
  { March_ast.Ast.mod_name = { txt = "Repl"; span = s };
    mod_decls = [main_decl] }

let wrap_let_as_module (b : March_ast.Ast.binding) =
  (* The JIT checks the initializer again as a function body. Retain the
     binding annotation so a Vault open sees the same element type. *)
  wrap_expr_as_module ?ret_ty:b.bind_ty b.bind_expr

(* The REPL's request: every capability kind (ocap phase 7 added the two
   outside IO, Actor.Introspect and Actor.Debug). *)
let repl_request = March_ast.Cap_request.repl_request

(** The REPL's launch (ocap phase 4, design §21): the full authority of the
    person at the terminal, the request ["IO, Actor.Introspect, Actor.Debug"]
    unscoped (every capability kind; ocap phase 7 added the two outside IO),
    which MARCH_GRANT /
    [--grant] narrows (a malformed or too-wide grant exits 2 here, before
    the first prompt).  Both engines hold an authority, the interpreter's
    and, under the JIT, the C runtime's, so each is launched; the C side
    only when a grant is set, since an unscoped launch with no grant sets
    nothing.  The JIT call is generated code, tagged like the control
    wiring so it may name the [@[stdlib_internal]] [Authority.launch_init].
    Returns the JIT context to keep using: [None] (the interpreter only) if
    the JIT launch fails, so no expression runs unnarrowed. *)
let launch_repl_authority env tc_env (jit_ctx : March_jit.Repl_jit.t option) =
  March_eval.Eval.launch_authority env (repl_request, false);
  let grant = String.trim (Option.value (Sys.getenv_opt "MARCH_GRANT") ~default:"") in
  match jit_ctx with
  | Some jit when grant <> "" ->
    let sp col =
      { March_ast.Ast.file = March_typecheck.Typecheck_builtins.control_wiring_file;
        start_line = 1; end_line = 1; start_col = col; end_col = col + 1 } in
    let e =
      March_ast.Ast.EApp
        (March_ast.Ast.EVar { txt = "Authority.launch_init"; span = sp 1 },
         [ March_ast.Ast.ELit (March_ast.Ast.LitString repl_request, sp 2);
           March_ast.Ast.ELit (March_ast.Ast.LitBool false, sp 3) ],
         sp 4) in
    (try
       ignore (March_jit.Repl_jit.run_expr jit ~tc_env (wrap_expr_as_module e));
       jit_ctx
     with _ ->
       Printf.eprintf "march: the JIT could not apply MARCH_GRANT; the REPL runs interpreted\n%!";
       None)
  | _ -> jit_ctx

(** Wrap a REPL declaration in a synthetic module for TIR lowering. *)
let wrap_decl_as_module
    (d : March_ast.Ast.decl) : March_ast.Ast.module_ =
  let s = March_ast.Ast.dummy_span in
  { March_ast.Ast.mod_name = { txt = "Repl"; span = s };
    mod_decls = [d] }

(* ── Capability checks for a declaration at the prompt (ocap phase 3) ────
   `check_decl` covers what one declaration can be judged on alone (the
   body-scan `needs` check, path scopes); function bounds, the module ceiling
   and host scopes need the whole program, so a `mod` declaration is checked
   again as part of one: the stdlib, every module accepted earlier this
   session, and the new one.  That program's full typecheck holds each
   function under its `needs` bound; [Cap_static.check_program] then runs the
   ceiling and host scopes on it lowered.  Their findings go into [ctx], so a
   declaration that exceeds its authority is rejected like a type error.  The
   REPL runs with full authority (ocap design §21), so `main`'s grant is
   never checked here.  A top-level `fn` at the prompt is not re-checked: it
   belongs to no module and may use the session's bindings. *)
let repl_check_caps ~stdlib_decls ~(prior_mods : March_ast.Ast.decl list) ~src
    (ctx : March_errors.Errors.ctx) (decl : March_ast.Ast.decl) : unit =
  match decl with
  | March_ast.Ast.DMod (_, _, _, dsp) when not (March_errors.Errors.has_errors ctx) ->
    let within (sp : March_ast.Ast.span) =
      sp.March_ast.Ast.file = dsp.March_ast.Ast.file
      && (sp.March_ast.Ast.start_line, sp.March_ast.Ast.start_col)
         >= (dsp.March_ast.Ast.start_line, dsp.March_ast.Ast.start_col)
      && (sp.March_ast.Ast.end_line, sp.March_ast.Ast.end_col)
         <= (dsp.March_ast.Ast.end_line, dsp.March_ast.Ast.end_col)
    in
    (* The entry span's FILE must be one no declaration has: lowering treats
       every top-level decl spanned in the entry's file as entry code, and
       renames those named like a builtin with a C symbol (`read`, `write`,
       `check`, … -> `read$u`, [Lower_state._builtin_shadows]).  With
       [dummy_span] that file is "<none>", which stdlib declarations carry
       too, so `File.read` was lowered as `File.read$u` while the prompt's
       module (file "") still called `File.read`: an unknown callee, defun
       made it an indirect call, and attribution saw no capability at all.
       Which names are renamed depends on the builtin table, so the check
       went silent on Linux x86_64 and, after phase 1, on macOS. *)
    let program = {
      March_ast.Ast.mod_name = { March_ast.Ast.txt = "Repl";
                                 span = { March_ast.Ast.dummy_span with
                                          March_ast.Ast.file = "<repl-cap-check>" } };
      mod_decls = stdlib_decls @ prior_mods @ [ decl ] } in
    let saved_files = !March_typecheck.Typecheck.stdlib_source_files in
    March_typecheck.Typecheck.stdlib_source_files :=
      March_typecheck.Typecheck_builtins.stdlib_span_files stdlib_decls;
    Fun.protect ~finally:(fun () ->
        March_typecheck.Typecheck.stdlib_source_files := saved_files)
      (fun () -> March_typecheck.Typecheck_nominal.isolated @@ fun () ->
         let unchecked why =
           March_errors.Errors.warning ctx ~code:March_errors.Code.cap_unchecked
             ~span:dsp
             (Printf.sprintf
                "The capability ceiling and host scopes were not checked: \
                 the compiler cannot build this module (%s)." why)
         in
         match March_typecheck.Typecheck.check_module_full program with
         | exception ((Out_of_memory | Stack_overflow) as e) -> raise e
         | exception e -> unchecked (Printexc.to_string e)
         | (errs, type_map, tc_env) ->
           let mine (d : March_errors.Errors.diagnostic) =
             within d.March_errors.Errors.span in
           let errors_here =
             List.filter (fun (d : March_errors.Errors.diagnostic) ->
                 d.severity = March_errors.Errors.Error && mine d)
               (March_errors.Errors.sorted errs) in
           let cap_code (d : March_errors.Errors.diagnostic) =
             (String.length d.code >= 4 && String.sub d.code 0 4 = "cap_")
             (* a scoped handle leaving its callback (ocap phase 8b): found by
                the whole-program check, like the ceiling *)
             || d.code = March_errors.Code.capture_escape in
           (* Only the capability errors are new here: anything else this
              declaration has, [check_decl] already reported. *)
           List.iter (fun d -> if cap_code d then March_errors.Errors.report ctx d)
             errors_here;
           (* A non-capability error here that [check_decl] did not report
              (the module checked alone with the stdlib and the session's
              modules disagrees with the prompt's env) stops the check:
              say so, never accept silently. *)
           (match List.filter (fun d -> not (cap_code d)) errors_here with
            | d :: _ when not (List.exists cap_code errors_here) ->
              unchecked (String.trim (List.hd (String.split_on_char '\n'
                                                  d.March_errors.Errors.message)))
            | _ -> ());
           if errors_here = [] then begin
             let input = {
               March_driver.Cap_static.desugared = program; stdlib_decls; tc_env;
               type_map; src; filename = dsp.March_ast.Ast.file;
               read_file = (fun _ -> src); cap_strict = true } in
             match March_driver.Cap_static.check_program ~opt:true ~is_js:false input with
             | March_driver.Cap_static.Unchecked why -> unchecked why
             | March_driver.Cap_static.Checked fs ->
               List.iter (function
                   | March_driver.Cap_static.Diag d -> March_errors.Errors.report ctx d
                   | March_driver.Cap_static.Bare text ->
                     March_errors.Errors.error ctx ~code:March_errors.Code.cap_ceiling
                       ~span:dsp (String.trim text))
                 fs
           end)
  | _ -> ()

(* A loaded file and the modules its imports pulled in, linked as the batch
   driver links a whole program ([Desugar.link_program]): an impl gets the
   default methods of an interface another file declares.  Each side is linked
   with the other as context, so neither's declarations are duplicated.
   Without it an `impl Greet(Mine) do end` of a MARCH_LIB_PATH module's
   interface had no `greet` at run time in either REPL mode. *)
let link_loaded (desugared : March_ast.Ast.module_) (extra_decls : March_ast.Ast.decl list) =
  let own = desugared.March_ast.Ast.mod_decls in
  ({ desugared with March_ast.Ast.mod_decls =
                      March_desugar.Desugar.link_program ~context:extra_decls own },
   March_desugar.Desugar.link_program ~context:own extra_decls)

(** Before loading [decl]: when it is a user module that takes a stdlib
    module's place (`mod Config` from config.march), that module leaves both
    envs, as a build drops it from the program.  The JIT's prelude holds the
    stdlib module's compiled functions under the same names, so the session
    goes on in the interpreter ([stop_jit]), like `march --jit` on such a
    program. *)
let make_room_for ~env ~tc_env ~stop_jit (decl : March_ast.Ast.decl) : unit =
  match decl with
  | March_ast.Ast.DMod (n, _, _, _) ->
    let m = n.March_ast.Ast.txt in
    (match March_resolver.Resolver.stdlib_replacement n n.March_ast.Ast.span.March_ast.Ast.file with
     | March_resolver.Resolver.Replaces _ ->
       env := List.filter (fun (k, _) -> not (String.starts_with ~prefix:(m ^ ".") k)) !env;
       tc_env := March_typecheck.Typecheck.forget_module m !tc_env;
       stop_jit ()
     | March_resolver.Resolver.Unrelated | March_resolver.Resolver.Reserved _ -> ())
  | _ -> ()

(** Whether `:load`ing [m] from [path] as a module is allowed: a file that
    declares a stdlib module's name is announced or refused, as an import of
    it is. *)
let check_loaded_module ~report path (m : March_ast.Ast.module_) : bool =
  match March_resolver.Resolver.stdlib_replacement m.March_ast.Ast.mod_name path with
  | March_resolver.Resolver.Unrelated -> true
  | March_resolver.Resolver.Replaces d -> report d; true
  | March_resolver.Resolver.Reserved e ->
    report (March_resolver.Resolver.diagnostic_of_error e); false

(** The resolver's refusals of user modules named like stdlib ones; its other
    errors are left to the checker, which reports the unknown module. *)
let report_stdlib_module_errors ~report errs =
  List.iter (fun e ->
      if March_resolver.Resolver.error_code e = March_errors.Code.stdlib_module_reserved then
        report (March_resolver.Resolver.diagnostic_of_error e)) errs

(** [Desugar.desugar_prompt_decl] with lemmas blanked, as every declaration
    the REPL runs is. *)
let desugar_prompt_decl ~errors ~session d =
  List.map March_desugar.Lemma_erase.blank_lemma_decl
    (March_desugar.Desugar.desugar_prompt_decl ~errors ~session d)

(** Non-TUI fallback REPL. *)
(* Load the declarations of a loaded file (its own and the modules its
   import resolution pulled in, library modules from MARCH_LIB_PATH among
   them) one at a time, as the REPL checks every input.  The batch driver
   checks them as one module, so their order there does not matter; here a
   module checked before one it calls ("Unknown module") fails although
   the program is fine.  So a declaration that fails is retried after the
   others, as long as a pass loads at least one more; what still fails then
   reports its diagnostics, in the file's order.  [load d] loads [d] and
   returns [None], or returns [Some report] without changing any state. *)
let load_in_dependency_order ?(on_stall : ('d list -> 'd list option) option)
    (decls : 'd list) (load : 'd -> (unit -> unit) option) : unit =
  let rec pass ~stall_ok pending =
    let failed = List.filter_map (fun d -> Option.map (fun r -> (d, r)) (load d)) pending in
    if failed = [] then ()
    else if List.length failed < List.length pending then pass ~stall_ok (List.map fst failed)
    else
      (* No progress. [on_stall] may load some of the stuck declarations
         another way (mutually recursive functions, which no one-at-a-time
         order can check) and hand back the rest for one more round. *)
      match (if stall_ok then on_stall else None) with
      | Some f ->
        (match f (List.map fst failed) with
         | Some rest -> pass ~stall_ok:(List.length rest < List.length failed) rest
         | None -> List.iter (fun (_, report) -> report ()) failed)
      | None -> List.iter (fun (_, report) -> report ()) failed
  in
  pass ~stall_ok:true decls

(** The [on_stall] fallback for a preloaded file: functions that are still
    unresolved after every one-at-a-time round (they call each other) are
    loaded together as one module named after the file's module, then that
    module is imported, so they are callable unqualified, as if loaded flat.
    The module carries the file's `needs` ([file_decls]), which the
    functions' own bounds must lie within.
    [load_now] loads one declaration and returns its failure report, if any.
    Returns the other stuck declarations for one more round, or [None] when
    there is no function to group. *)
let preload_group_stalled_fns ~mod_name ~file_decls ~load_now (stuck : March_ast.Ast.decl list) =
  let fns, rest = List.partition (function March_ast.Ast.DFn _ -> true | _ -> false) stuck in
  if fns = [] then None
  else begin
    let sp = March_ast.Ast.dummy_span in
    let name = { March_ast.Ast.txt = mod_name; span = sp } in
    (* The file's `needs` go with the functions: a module's functions may
       only need what the module declares. *)
    let needs = List.filter (function March_ast.Ast.DNeeds _ -> true | _ -> false) file_decls in
    let group = March_ast.Ast.DMod (name, March_ast.Ast.Public, needs @ fns, sp) in
    (match load_now group with
     | Some report -> report ()
     | None ->
       let open_it = March_ast.Ast.DUse
           ({ March_ast.Ast.use_path = [ name ]; use_sel = March_ast.Ast.UseAll }, sp) in
       (match load_now open_it with Some report -> report () | None -> ()));
    Some rest
  end

(** Check [ds] on [tc_env], which carries the diagnostics context, and return
    the environment after them.  Several are modules that use each other, which
    are checked as one unit, as the batch driver checks a program's modules. *)
let check_together (tc_env : March_typecheck.Typecheck.env) (ds : March_ast.Ast.decl list) =
  match ds with
  | [ d ] -> March_typecheck.Typecheck.check_decl tc_env d
  | _ ->
    let _, _, env =
      March_typecheck.Typecheck.check_module_with_env_full tc_env
        { March_ast.Ast.mod_name = { txt = "Repl"; span = March_ast.Ast.dummy_span };
          mod_decls = ds } in
    env

(** The [on_stall] fallback for modules that use each other: no one-at-a-time
    order can check them, so each such group is loaded at once ([load_group]).
    Returns the other stuck declarations, or [None] when there is no group. *)
let load_module_cycles ~load_group (stuck : March_ast.Ast.decl list) =
  let mods = List.filter (function March_ast.Ast.DMod _ -> true | _ -> false) stuck in
  ignore (March_typecheck.Typecheck_reorder.reorder_decls mods);
  let cycles =
    List.filter_map (fun (_, _, is_last, members) ->
        if is_last && List.length members > 1 then Some members else None)
      !March_typecheck.Typecheck_reorder.last_dep_groups in
  if cycles = [] then None
  else begin
    let in_group g = function
      | March_ast.Ast.DMod (n, _, _, _) -> List.mem n.March_ast.Ast.txt g
      | _ -> false in
    List.iter (fun g ->
        match load_group (List.filter (in_group g) mods) with
        | Some report -> report ()
        | None -> ()) cycles;
    Some (List.filter (fun d -> not (List.exists (fun g -> in_group g d) cycles)) stuck)
  end

(** How a preloaded file is loaded.  Usually its declarations are loaded flat,
    so its names are in scope at the prompt, its private ones too.  A module it
    imports may name them through the file's own module, `App.f`; there must
    then be a module `App`, so the file is loaded as one, which is then
    imported. *)
let preload_decls (file : March_ast.Ast.module_) (extra_decls : March_ast.Ast.decl list) =
  let open March_ast.Ast in
  let name = file.mod_name.txt in
  if not (March_typecheck.Typecheck_types.StringSet.mem name
            (March_typecheck.Typecheck_reorder.module_refs_in_decls ~deep:true
               (extra_decls @ file.mod_decls)))
  then extra_decls @ file.mod_decls
  else
    let directives =
      List.filter (function DUse _ | DAlias _ -> true | _ -> false) file.mod_decls in
    extra_decls
    @ (DMod (file.mod_name, Public, file.mod_decls, dummy_span) :: directives)
    @ [ DUse ({ use_path = [ file.mod_name ]; use_sel = UseAll }, dummy_span) ]

(** Compile a function declared at the prompt with the JIT, shared by the
    line and TUI loops. Returns the bound name. A [Failure] from the JIT is
    NOT caught: the caller reports it as a jit error, and [tc_env] is left
    unchanged, so a function that failed to compile is neither printed as
    defined nor known to the typechecker. (The TUI loop used to swallow the
    failure and print [val f = <fn>];
    specs/progress/2026-11-23-repl-tui-fn-decl-swallows-jit-failure.md.) *)
let jit_prompt_fn_decl jit ~source ~tc_env ~tc_ok ~new_tc d' =
  let bind_name = match d' with
    | March_ast.Ast.DFn (def, _) -> def.fn_name.txt
    | _ -> invalid_arg "jit_prompt_fn_decl: not a fn declaration"
  in
  let m = wrap_decl_as_module d' in
  March_jit.Repl_jit.run_decl ~source jit ~tc_env:!tc_env ~is_fn_decl:true ~bind_name m;
  if tc_ok then
    tc_env := { new_tc with March_typecheck.Typecheck.errors = March_errors.Errors.create () };
  bind_name

(** The text the REPL shows for a binding the JIT compiled: the bound name
    compiled as an expression, which reads the binding's slot and formats it
    as any result is.  Reading the slot, not re-running the right-hand side,
    keeps the binding's effects (a print, a write) to the one run. *)
let jit_binding_text jit ~tc_env name =
  let ty_str =
    match March_typecheck.Typecheck.StrMap.find_opt name tc_env.March_typecheck.Typecheck.vars with
    | None -> "?"
    | Some scheme ->
      March_typecheck.Typecheck.pp_ty (March_typecheck.Typecheck.repr
        (March_typecheck.Typecheck.instantiate tc_env.March_typecheck.Typecheck.level tc_env scheme)) in
  (* The heap printer reads a value through its type's layout, which it gets
     right for the standard data types but not for every user or native type
     (a model record holding NativeF32Arr weights crashed it).  Print the
     value for types made only of these; show anything else by its type. *)
  let printable = [ "Int"; "Float"; "Bool"; "String"; "Char"; "Unit"; "Atom";
                    "List"; "Option"; "Result" ] in
  let words =
    let buf = Buffer.create 16 and out = ref [] in
    String.iter (fun c ->
        if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_'
        then Buffer.add_char buf c
        else if Buffer.length buf > 0 then (out := Buffer.contents buf :: !out; Buffer.clear buf))
      ty_str;
    if Buffer.length buf > 0 then out := Buffer.contents buf :: !out;
    !out in
  let contains_arrow =
    let n = String.length ty_str in
    let rec go i = i + 1 < n && ((ty_str.[i] = '-' && ty_str.[i + 1] = '>') || go (i + 1)) in
    go 0 in
  (* A function shows as `<fn>`, as the REPL always showed one. *)
  if contains_arrow then "<fn>"
  else if words <> [] && List.for_all (fun w -> List.mem w printable) words then begin
    let e = March_ast.Ast.EVar { txt = name; span = March_ast.Ast.dummy_span } in
    try snd (March_jit.Repl_jit.run_expr jit ~tc_env (wrap_expr_as_module e))
    with _ -> "<" ^ ty_str ^ ">"
  end else "<" ^ ty_str ^ ">"

(** Compile a module's functions into the JIT dylib, so a later compiled
    fragment can call them: a fragment only declares functions an earlier
    fragment compiled, so a module the interpreter alone loaded (typed at the
    prompt, or pulled in by `import`) is an unknown callee to the JIT.
    [tc_env] is the environment from BEFORE the declaration. *)
let jit_register_mod jit_ctx ~tc_env (decl : March_ast.Ast.decl) =
  match jit_ctx, decl with
  (* An interface or impl typed at the prompt too, as the preload registers
     them: without it the JIT never saw a prompt `impl Show(Mine)` and
     `show(Mine(2))` took the structural fallback. *)
  | Some jit, (March_ast.Ast.DMod _ | March_ast.Ast.DInterface _ | March_ast.Ast.DImpl _) ->
    (try March_jit.Repl_jit.register_module_decl jit ~tc_env decl
     with exn -> Printf.eprintf "jit: module registration: %s\n%!" (Printexc.to_string exn))
  | _ -> ()

(** [jit_register_mod] for modules loaded as one group; nothing for one
    declaration, which goes through [jit_register_mod]'s callers. *)
let jit_register_group jit_ctx ~tc_env (ds : March_ast.Ast.decl list) =
  match jit_ctx, ds with
  | Some _, ([] | [ _ ]) | None, _ -> ()
  | Some jit, ds ->
    (try March_jit.Repl_jit.register_module_group jit ~tc_env ds
     with exn -> Printf.eprintf "jit: module registration: %s\n%!" (Printexc.to_string exn))

(** Compile a top-level fn of a preloaded file into the JIT, as a fn typed
    at the prompt is ([Repl_jit.run_decl]): the preload loads the file's
    declarations flat, and only a `mod` was registered with the JIT, so a
    prompt line calling one of the file's fns was an unknown callee.
    [tc_env] is the environment from BEFORE the declaration. *)
let jit_register_fn jit_ctx ~tc_env (decl : March_ast.Ast.decl) =
  match jit_ctx, decl with
  | Some jit, March_ast.Ast.DFn (def, _) ->
    (try
       March_jit.Repl_jit.run_decl jit ~tc_env ~is_fn_decl:true
         ~bind_name:def.March_ast.Ast.fn_name.March_ast.Ast.txt (wrap_decl_as_module decl)
     with exn -> Printf.eprintf "jit: fn registration: %s\n%!" (Printexc.to_string exn))
  | _ -> ()

(** Whether MARCH_REPL_INTERP asks for the interpreter: set to anything but
    empty, `0`, `false` or `no`.  It used to be any value at all, so
    `MARCH_REPL_INTERP=0` (how a Scroll notebook turns the interpreter off)
    still selected it. *)
let interp_requested () =
  match Sys.getenv_opt "MARCH_REPL_INTERP" with
  | None -> false
  | Some v ->
    (match String.lowercase_ascii (String.trim v) with
     | "" | "0" | "false" | "no" -> false
     | _ -> true)

(** Asked before `:load FILE` / `:reload` loads a file: [Error text] refuses
    the load and [text] is shown.  The driver installs the dependency-grant
    check `march repl FILE` runs on its entry (bin/main.ml); the default
    accepts everything. *)
let load_check : (string -> (unit, string) result) ref = ref (fun _ -> Ok ())

let run_simple ?(stdlib_decls=[]) ?(debug_hooks=None) ?(initial_env=None) ?(jit_ctx=(None : March_jit.Repl_jit.t option)) ?(preload_file=None) () =
  let use_jit = jit_ctx <> None && not (interp_requested ()) in
  let jit_ctx = if use_jit then jit_ctx else None in
  let is_debug = debug_hooks <> None in
  let scroll_mode = Sys.getenv_opt "MARCH_SCROLL_MODE" = Some "1" in
  (* MARCH_SCROLL_SENTINEL overrides the default sentinel so user output that
     happens to contain "__SCROLL_DONE__" cannot corrupt the sentinel counter. *)
  let scroll_sentinel =
    match Sys.getenv_opt "MARCH_SCROLL_SENTINEL" with
    | Some s when s <> "" -> s
    | _ -> "__SCROLL_DONE__"
  in
  if is_debug then
    Printf.printf "\n[debug] Breakpoint hit — :continue to resume, :help for commands\n%!"
  else if not scroll_mode then
    Printf.printf "March REPL — :quit to exit, :env to list bindings\n%!";
  let type_map = Hashtbl.create 64 in
  let base_e  = March_eval.Eval.task_builtins @ March_eval.Eval.base_env in
  let base_tc = March_typecheck.Typecheck.base_env
    (March_errors.Errors.create ()) type_map in
  let t_s0 = Unix.gettimeofday () in
  let content_hash = stdlib_content_hash stdlib_decls in
  let (e0, tc0) = match initial_env with
    | Some e -> (e, base_tc)
    | None   ->
      (match load_cached_tc_env ~content_hash ~type_map with
       | Some cached_tc ->
         let t_s1 = Unix.gettimeofday () in
         Printf.eprintf "[timing] tc_env cache hit: %.3fs\n%!" (t_s1 -. t_s0);
         let e0 = eval_decls_only base_e stdlib_decls in
         let t_s2 = Unix.gettimeofday () in
         Printf.eprintf "[timing] eval_decls: %.3fs\n%!" (t_s2 -. t_s1);
         (e0, cached_tc)
       | None ->
         let tc_pre = preregister_stdlib_types base_tc stdlib_decls in
         let t_s1 = Unix.gettimeofday () in
         Printf.eprintf "[timing] preregister: %.3fs\n%!" (t_s1 -. t_s0);
         let (e0, tc0) = load_decls_into_env base_e tc_pre stdlib_decls in
         let t_s2 = Unix.gettimeofday () in
         Printf.eprintf "[timing] load_decls: %.3fs\n%!" (t_s2 -. t_s1);
         save_cached_tc_env ~content_hash tc0;
         (e0, tc0))
  in
  let t_s3 = Unix.gettimeofday () in
  maybe_precompile_stdlib ~content_hash jit_ctx ~stdlib_decls ~type_map;
  let t_s4 = Unix.gettimeofday () in
  Printf.eprintf "[timing] precompile: %.3fs\n%!" (t_s4 -. t_s3);
  let jit_ctx =
    if initial_env = None && not is_debug then launch_repl_authority e0 tc0 jit_ctx
    else jit_ctx in
  let env         = ref e0 in
  let tc_env      = ref tc0 in
  let result_h    = Result_vars.create () in
  let hist        = History.create ~max_size:(history_size ()) in
  History.load hist (history_path ());
  let prompt_num  = ref 1 in
  let running     = ref true in
  let buf         = Buffer.create 64 in
  let first_line  = ref true in
  let show_type   = ref false in
  let loaded_file : string option ref = ref None in
  (* Modules accepted this session, for [repl_check_caps]. *)
  let accepted_mods : March_ast.Ast.decl list ref = ref [] in
  (* Declarations typed at the prompt or preloaded, newest first, for a later
     `derive` or `satisfy` line ([Desugar.desugar_prompt_decl]). *)
  let session_decls : March_ast.Ast.decl list ref = ref [] in
  (* Actor declarations live only in the interpreter's scheduler. Once a
     DActor is seen we disable the JIT paths so spawn/send/run_until_idle
     always go through the interpreter — otherwise JIT-compiled calls hit
     the runtime's C scheduler, which has no actor registered. *)
  let actors_declared = ref false in
  (* Tracks the raw source of the form currently being processed so the
     outer catch-all (below) can render a ParseError diagnostic (e.g. the
     B6 pipe-into-match desugar check) the same way the batch driver does,
     instead of falling through to a bare "internal error: ...". *)
  let last_src    = ref "" in

  let print_diag (d : March_errors.Errors.diagnostic) =
    let src = Buffer.contents buf in
    Printf.eprintf "%s\n\n%!"
      (March_errors.Errors.render_diagnostic ~src d)
  in

  (* A diagnostic about a file, not about the typed input. *)
  let print_file_diag (d : March_errors.Errors.diagnostic) =
    let filename = d.span.March_ast.Ast.file in
    let src = try March_resolver.Resolver.read_file filename with Sys_error _ -> "" in
    Printf.eprintf "%s\n\n%!" (March_errors.Errors.render_diagnostic ~src ~filename d)
  in
  let stop_jit () =
    if jit_ctx <> None && not !actors_declared then
      Printf.eprintf
        "march: the JIT does not support a replaced stdlib module yet; running interpreted from here (bind earlier `let`s again)\n%!";
    actors_declared := true
  in

  (* Load a file path into env/tc_env, printing any errors to stderr. *)
  let rec load_decls_list ?on_stall path all_decls =
    let load_one_decl path d = load_decls_together path [ d ] in
    let on_stall stuck =
      match load_module_cycles ~load_group:(load_decls_together path) stuck with
      | Some rest -> Some rest
      | None -> Option.bind on_stall (fun f -> f (load_one_decl path) stuck) in
    load_in_dependency_order ~on_stall all_decls (load_one_decl path)
  and load_decls_together path decls =
      List.iter (make_room_for ~env ~tc_env ~stop_jit) decls;
      let input_ctx = March_errors.Errors.create () in
      let input_tc  = { !tc_env with errors = input_ctx } in
      let new_tc    = check_together input_tc decls in
      if March_errors.Errors.has_errors input_ctx then
        Some (fun () -> List.iter print_diag (March_errors.Errors.sorted input_ctx))
      else begin
        (try
          env    := March_eval.Eval.(match decls with [ d ] -> eval_decl !env d | ds -> eval_module_group !env ds);
          March_eval.Eval.install_global_tail !env;
          tc_env := register_module_impls
              { new_tc with errors = March_errors.Errors.create () } decls;
          (* Register DMod functions in the JIT dylib so ORC can resolve
             module-qualified names (Counter.create etc.) in later fragments.
             Uses input_tc (the env before the DMod) to avoid double-definition. *)
          jit_register_group jit_ctx ~tc_env:input_tc decls;
          List.iter (fun decl -> match jit_ctx, decl with
           | Some _, March_ast.Ast.DMod _ when List.length decls > 1 -> ()
           | Some jit, (March_ast.Ast.DMod _ | March_ast.Ast.DInterface _ | March_ast.Ast.DImpl _) ->
             (try March_jit.Repl_jit.register_module_decl jit ~tc_env:input_tc decl
              with exn ->
                Printf.eprintf "jit: module registration: %s\n%!" (Printexc.to_string exn))
           | _, March_ast.Ast.DFn _ when not !actors_declared ->
             jit_register_fn jit_ctx ~tc_env:input_tc decl
           (* An import in the file maps its short names for later
              fragments, as one typed at the prompt does. *)
           | Some jit, March_ast.Ast.DUse (ud, _) -> March_jit.Repl_jit.register_use jit ud
           | _ -> ()) decls
        with exn ->
          Printf.eprintf "runtime error loading %s: %s\n%!" path (Printexc.to_string exn));
        None
      end
  in

  let parse_file path =
    match (try
      let ic = open_in path in
      let n  = in_channel_length ic in
      let b  = Bytes.create n in
      really_input ic b 0 n;
      close_in ic;
      Some (Bytes.to_string b)
    with Sys_error msg -> Printf.eprintf "error: cannot open %s: %s\n%!" path msg; None) with
    | None -> None
    | Some file_src ->
      let lexbuf = Lexing.from_string file_src in
      (* Spans carry the file's name, as in the batch driver: a restrict's
         refusal names `<basename>:<line>` (ocap p5), not `.:<line>`. *)
      Lexing.set_filename lexbuf path;
      (match (try
        let m = March_parser.Parse.module_of_lexbuf lexbuf in
        Some (let d = March_desugar.Desugar.desugar_module m in
              { d with March_ast.Ast.mod_decls = March_desugar.Lemma_erase.blank_lemmas d.March_ast.Ast.mod_decls })
      with exn ->
        Printf.eprintf "parse error in %s: %s\n%!" path (Printexc.to_string exn); None) with
      | None -> None
      | Some desugared ->
        let (import_errs, extra_decls, _user_files) =
          March_resolver.Resolver.resolve_imports ~on_warning:print_file_diag
            ~source_file:path desugared in
        List.iter (fun ((_, span, msg) as e) ->
          if March_resolver.Resolver.error_code e = March_errors.Code.stdlib_module_reserved then
            print_file_diag (March_resolver.Resolver.diagnostic_of_error e)
          else
            Printf.eprintf "%s:%d: import error: %s\n%!"
              span.March_ast.Ast.file span.March_ast.Ast.start_line msg
        ) import_errs;
        Some (link_loaded desugared extra_decls))
  in

  (* :load — wraps in a DMod so names are qualified (e.g. DbTest.main). *)
  let do_load_file path =
    match March_typecheck.Typecheck_nominal.isolated (fun () -> !load_check path) with
    | Error msg -> Printf.eprintf "%s\n%!" msg
    | Ok () ->
    match parse_file path with
    | None -> ()
    | Some (desugared, _) when not (check_loaded_module ~report:print_file_diag path desugared) -> ()
    | Some (desugared, extra_decls) ->
      let file_mod =
        March_ast.Ast.DMod (
          desugared.March_ast.Ast.mod_name,
          March_ast.Ast.Public,
          desugared.March_ast.Ast.mod_decls,
          March_ast.Ast.dummy_span)
      in
      load_decls_list path (extra_decls @ [file_mod]);
      Printf.printf "loaded %s\n%!" path;
      loaded_file := Some path
  in

  (* Preload (forge interactive) — processes flat so top-level imports fire,
     opening imported namespaces (Connection, Config, etc.) into REPL scope. *)
  let do_preload_file path =
    match parse_file path with
    | None -> ()
    | Some (desugared, extra_decls) ->
      let mod_name = desugared.March_ast.Ast.mod_name.March_ast.Ast.txt in
      load_decls_list
        ~on_stall:(fun load_now ->
            preload_group_stalled_fns ~mod_name
              ~file_decls:desugared.March_ast.Ast.mod_decls ~load_now)
        path (preload_decls desugared extra_decls);
      session_decls := List.rev_append desugared.March_ast.Ast.mod_decls !session_decls;
      Printf.printf "loaded %s\n%!" path;
      loaded_file := Some path
  in

  (* Preload a file before entering the loop (e.g. from forge interactive). *)
  Option.iter do_preload_file preload_file;

  (* Show :where immediately on entry. *)
  (match debug_hooks with
   | Some h -> List.iter (fun s -> Printf.printf "%s\n%!" s) (h.dh_where ())
   | None   -> ());

  while !running do
    (try
       let prompt =
         if is_debug then Printf.sprintf "dbg(%d)> " !prompt_num
         else Printf.sprintf "march(%d)> " !prompt_num
       in
       let cont   = String.make (String.length prompt) ' ' in
       if not scroll_mode then Printf.printf "%s%!" (if !first_line then prompt else cont);
       first_line := false;
       (match (try Some (input_line stdin) with End_of_file -> None) with
        | None ->
          let s = Buffer.contents buf in
          if s = "" then running := false
          else begin
            Buffer.clear buf;
            first_line := true;
            incr prompt_num
          end
        | Some line ->
          if Buffer.length buf > 0 then Buffer.add_char buf '\n';
          Buffer.add_string buf line;
          let contents = Buffer.contents buf in
          if Multiline.is_complete contents && String.trim line <> "" then begin
            let src = contents in
            last_src := src;
            Buffer.clear buf;
            first_line := true;
            incr prompt_num;
            History.add hist src;
            (match String.trim src with
             | ":scroll_done" when scroll_mode -> ()  (* emit sentinel only; no other action *)
             | ":quit" | ":q" -> if is_debug then exit 0 else running := false
             | ":continue" | ":c" when is_debug -> running := false
             | ":where" | ":w" when is_debug ->
               (match debug_hooks with
                | Some h -> List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_where ())
                | None -> ())
             | ":stack" | ":sk" when is_debug ->
               (match debug_hooks with
                | Some h -> List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_stack ())
                | None -> ())
             | ":trace" | ":t" when is_debug ->
               (match debug_hooks with
                | Some h -> List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_trace 10)
                | None -> ())
             | ":replay" | ":r" when is_debug ->
               (match debug_hooks with
                | Some h ->
                  (match h.dh_replay !env with
                   | None   -> Printf.printf "[replay] Done (exception or no frame).\n%!"
                   | Some v -> Printf.printf "[replay] Result: %s\n%!"
                                 (March_eval.Eval.value_to_string v))
                | None -> ())
             | ":actors" when is_debug ->
               (match debug_hooks with
                | Some h -> List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_actors ())
                | None -> ())
             | s when is_debug && String.length s >= 7 && String.sub s 0 7 = ":actor " ->
               (match debug_hooks with
                | Some h ->
                  let rest = String.trim (String.sub s 7 (String.length s - 7)) in
                  let (pid, goto_msg) =
                    match String.split_on_char ' ' rest with
                    | [p] -> (int_of_string p, None)
                    | [p; m] -> (int_of_string p, Some (int_of_string m))
                    | _ -> raise (Failure "bad :actor args")
                  in
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_actor pid goto_msg);
                  (match goto_msg with
                   | Some _ -> (match h.dh_frame_env () with Some e -> env := e | None -> ())
                   | None -> ())
                | None -> ())
             | s when is_debug && String.length s >= 6 && String.sub s 0 5 = ":back" ->
               (match debug_hooks with
                | Some h ->
                  let n = (try int_of_string (String.trim (String.sub s 5 (String.length s - 5)))
                           with _ -> 1) in
                  let _pos = h.dh_back n in
                  (match h.dh_frame_env () with Some e -> env := e | None -> ());
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_where ())
                | None -> ())
             | s when is_debug && String.length s >= 8 && String.sub s 0 8 = ":forward" ->
               (match debug_hooks with
                | Some h ->
                  let n = (try int_of_string (String.trim (String.sub s 8 (String.length s - 8)))
                           with _ -> 1) in
                  let _pos = h.dh_forward n in
                  (match h.dh_frame_env () with Some e -> env := e | None -> ());
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_where ())
                | None -> ())
             | ":step" | ":s" when is_debug ->
               (match debug_hooks with
                | Some h ->
                  let _pos = h.dh_forward 1 in
                  (match h.dh_frame_env () with Some e -> env := e | None -> ());
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_where ())
                | None -> ())
             | s when is_debug && String.length s >= 6 && String.sub s 0 6 = ":goto " ->
               (match debug_hooks with
                | Some h ->
                  let n = (try int_of_string (String.trim (String.sub s 6 (String.length s - 6)))
                           with _ -> 0) in
                  let _pos = h.dh_goto n in
                  (match h.dh_frame_env () with Some e -> env := e | None -> ());
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_where ())
                | None -> ())
             | s when is_debug && String.length s >= 7 && String.sub s 0 7 = ":trace " ->
               (match debug_hooks with
                | Some h ->
                  let n = (try int_of_string (String.trim (String.sub s 6 (String.length s - 6)))
                           with _ -> 10) in
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_trace n)
                | None -> ())
             | s when is_debug && String.trim s = ":diff" ->
               (match debug_hooks with
                | Some h ->
                  let baseline = List.map fst e0 in
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_diff 1 baseline)
                | None -> ())
             | s when is_debug && String.length s >= 6 && String.sub s 0 6 = ":diff " ->
               (match debug_hooks with
                | Some h ->
                  let n = (try int_of_string (String.trim (String.sub s 6 (String.length s - 6)))
                           with _ -> 1) in
                  let baseline = List.map fst e0 in
                  List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_diff n baseline)
                | None -> ())
             | s when is_debug && String.length s > 6 && String.sub s 0 6 = ":find " ->
               (match debug_hooks with
                | Some h ->
                  let expr_src = String.trim (String.sub s 6 (String.length s - 6)) in
                  let lexbuf = Lexing.from_string expr_src in
                  (match (try Some (March_parser.Parse.repl_input_of_lexbuf lexbuf)
                          with _ -> None) with
                   | Some (March_ast.Ast.ReplExpr e) ->
                     let e' = March_desugar.Desugar.desugar_expr e in
                     Printf.printf "Searching...\n%!";
                     let pred frame_env =
                       match March_eval.Eval.eval_expr frame_env e' with
                       | March_eval.Eval.VBool b -> b
                       | _ -> false
                     in
                     (match h.dh_find pred with
                      | None -> Printf.printf "Not found.\n%!"
                      | Some idx ->
                        Printf.printf "Found at frame %d.\n%!" idx;
                        (match h.dh_frame_env () with Some e -> env := e | None -> ());
                        List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_where ()))
                   | _ -> Printf.eprintf "parse error in :find expression\n%!")
                | None -> ())
             | s when is_debug && String.length s > 7 && String.sub s 0 7 = ":watch " ->
               let expr_src = String.trim (String.sub s 7 (String.length s - 7)) in
               Printf.printf "watch: %s (use :watches to list, :unwatch to remove)\n%!" expr_src;
               (* Watches are TUI-only in simple mode — just acknowledge *)
             | s when is_debug && (s = ":watches") ->
               Printf.printf "(watch expressions only available in TUI mode)\n%!"
             | s when is_debug && String.length s > 9 && String.sub s 0 9 = ":unwatch " ->
               Printf.printf "(watch expressions only available in TUI mode)\n%!"
             | s when is_debug && String.length s > 7 && String.sub s 0 7 = ":tsave " ->
               (match debug_hooks with
                | Some h ->
                  let path = String.trim (String.sub s 7 (String.length s - 7)) in
                  (match h.dh_save_trace path with
                   | Ok () -> Printf.printf "Trace saved to %s.\n%!" path
                   | Error msg -> Printf.eprintf "error: %s\n%!" msg)
                | None -> ())
             | s when is_debug && String.length s > 7 && String.sub s 0 7 = ":tload " ->
               (match debug_hooks with
                | Some h ->
                  let path = String.trim (String.sub s 7 (String.length s - 7)) in
                  (match h.dh_load_trace path with
                   | Ok () ->
                     Printf.printf "Trace loaded from %s.\n%!" path;
                     List.iter (fun s -> Printf.printf "%s\n" s) (h.dh_where ())
                   | Error msg -> Printf.eprintf "error: %s\n%!" msg)
                | None -> ())
             | ":set +t" ->
               show_type := true;
               Printf.printf "type display: on  (`:set -t` to disable)\n%!"
             | ":set -t" ->
               show_type := false;
               Printf.printf "type display: off\n%!"
             | ":env" ->
               let env_baseline = if is_debug then e0 else March_eval.Eval.base_env in
               List.iter (fun (k, _) ->
                 if not (List.mem_assoc k env_baseline) then
                   Printf.printf "  %s\n" k
               ) !env
             | ":clear" ->
               (* Clear terminal screen and reprint prompt on next iteration *)
               Printf.printf "\027[2J\027[H%!"
             | ":reset" when not is_debug ->
               env    := e0;
               March_eval.Eval.install_global_tail !env;
               tc_env := tc0;
               session_decls := [];
               Printf.printf "REPL state reset.\n%!"
             | ":help" ->
               if is_debug then
               List.iter (fun s -> Printf.printf "%s\n" s) [
                 "Debug commands:";
                 "  :continue :c        — resume execution";
                 "  :back [n]           — step back n frames (default 1)";
                 "  :forward [n]        — step forward n frames (default 1)";
                 "  :step :s            — step forward 1 frame";
                 "  :goto N             — jump to absolute frame N";
                 "  :trace [n] :t [n]   — show last n trace frames (default 10)";
                 "  :where :w           — show current position";
                 "  :stack :sk          — show call stack";
                 "  :diff [n]           — env diff vs n frames back (default 1)";
                 "  :find <expr>        — find frame where expr is true";
                 "  :replay :r          — replay from current frame with current env";
                 "  :actors             — list actors with message counts";
                 "  :actor <pid> [n]    — show actor message history (jump to msg n)";
                 "  :tsave <path>       — save trace to file";
                 "  :tload <path>       — load trace from file";
                 "  :env                — list bindings";
                 "  :quit :q            — exit program";
                 "";
                 "Any other input is evaluated as a March expression.";
               ]
               else
               List.iter (fun s -> Printf.printf "%s\n" s) [
                 "Commands:";
                 "  :quit :q            — exit";
                 "  :env                — list bindings in scope";
                 "  :type <expr>        — show inferred type without evaluating";
                 "  :inspect <expr>     — show type and value";
                 "  :doc <name>         — show documentation for a name";
                 "  :load <file>        — load a .march source file";
                 "  :reload             — reload the last :load-ed file";
                 "  :clear              — clear screen";
                 "  :reset              — reset all bindings to stdlib baseline";
                 "  :set +t             — show inferred type after each expression";
                 "  :set -t             — hide inferred type (default)";
                 "  :help               — this message";
                 "";
                 "Aliases: :i = :inspect  :t = :type (outside debug mode)";
               ]
             | src when String.length src > 5 && String.sub src 0 5 = ":load" && not is_debug ->
               let path = String.trim (String.sub src 5 (String.length src - 5)) in
               if path = "" then
                 Printf.eprintf "usage: :load <file>\n%!"
               else
                 do_load_file path
             | ":reload" when not is_debug ->
               (match !loaded_file with
                | None -> Printf.printf "Nothing to reload (use :load <file> first).\n%!"
                | Some path ->
                  env    := e0;
                  tc_env := tc0;
                  do_load_file path;
                  Printf.printf "reloaded %s\n%!" path)
             | ":reload" when is_debug ->
               Printf.printf "Nothing to reload.\n%!"
             | src when String.length src > 5 && String.sub src 0 5 = ":type" ->
               let expr_src = String.trim (String.sub src 5 (String.length src - 5)) in
               if expr_src = "" then
                 Printf.eprintf "usage: :type <expr>\n%!"
               else begin
                 let lexbuf = Lexing.from_string expr_src in
                 (match (try Some (March_parser.Parse.repl_input_of_lexbuf lexbuf)
                         with _ -> None) with
                 | Some (March_ast.Ast.ReplExpr e) ->
                   let e' = March_desugar.Desugar.desugar_expr e in
                   let input_ctx = March_errors.Errors.create () in
                   let input_tc  = { !tc_env with errors = input_ctx } in
                   let inferred  = March_typecheck.Typecheck.infer_repl_expr input_tc e' in
                   let ty_str    = March_typecheck.Typecheck.pp_ty
                     (March_typecheck.Typecheck.repr inferred) in
                   if March_errors.Errors.has_errors input_ctx then
                     Printf.eprintf "type error\n%!"
                   else
                     Printf.printf "- : %s\n%!" ty_str
                 | _ -> Printf.eprintf "parse error\n%!")
               end
             | src when (let t = String.trim src in
                          (String.length t >= 8 && String.sub t 0 8 = ":inspect")
                          || (String.length t >= 2 && String.sub t 0 2 = ":i"
                              && (String.length t = 2 || t.[2] = ' '))) && not is_debug ->
               (* :inspect expr  /  :i expr — show type and value *)
               let prefix_len =
                 let t = String.trim src in
                 if String.length t >= 8 && String.sub t 0 8 = ":inspect" then 8
                 else 2
               in
               let expr_src = String.trim (String.sub (String.trim src) prefix_len
                 (String.length (String.trim src) - prefix_len)) in
               if expr_src = "" then
                 Printf.eprintf "usage: :inspect <expr>\n%!"
               else begin
                 let lexbuf = Lexing.from_string expr_src in
                 (match (try Some (March_parser.Parse.repl_input_of_lexbuf lexbuf)
                         with _ -> None) with
                 | Some (March_ast.Ast.ReplExpr e) ->
                   let e' = March_desugar.Desugar.desugar_expr e in
                   let input_ctx = March_errors.Errors.create () in
                   let input_tc  = { !tc_env with errors = input_ctx } in
                   let inferred  = March_typecheck.Typecheck.infer_repl_expr input_tc e' in
                   let ty_str    = March_typecheck.Typecheck.pp_ty
                     (March_typecheck.Typecheck.repr inferred) in
                   if March_errors.Errors.has_errors input_ctx then
                     Printf.eprintf "type error\n%!"
                   else begin
                     (March_eval.Eval.clear_march_stack ();
                      try
                        let v   = March_eval.Eval.eval_expr !env e' in
                        let vs  = March_eval.Eval.value_to_string_pretty v in
                        Printf.printf "type  : %s\nvalue : %s\n%!" ty_str vs
                      with
                      | March_eval.Eval.Eval_error msg ->
                        March_eval.Eval.clear_march_stack ();
                        Printf.eprintf "runtime error: %s\n%!" msg
                      | exn ->
                        March_eval.Eval.clear_march_stack ();
                        Printf.eprintf "error: %s\n%!" (Printexc.to_string exn))
                   end
                 | _ -> Printf.eprintf "parse error\n%!")
               end
             | src when String.length src > 4 && String.sub src 0 4 = ":doc" ->
               let name = String.trim (String.sub src 4 (String.length src - 4)) in
               if name = "" then
                 Printf.eprintf "usage: :doc <name>\n%!"
               else begin
                 match March_eval.Eval.lookup_doc name with
                 | Some s -> Printf.printf "%s\n%!" s
                 | None   -> Printf.printf "No documentation found for %s\n%!" name
               end
             | src when String.trim src = "" -> ()
             | src ->
               (match parse_repl_input src
                        ~report:(fun rendered -> Printf.eprintf "%s\n%!" rendered) with
               | None | Some March_ast.Ast.ReplEOF -> ()
               | Some (March_ast.Ast.ReplDecl d) ->
                 let expand_ctx = March_errors.Errors.create () in
                 let expanded = desugar_prompt_decl ~errors:expand_ctx
                     ~session:!session_decls d in
                 List.iter print_diag (March_errors.Errors.sorted expand_ctx);
                 expanded |> List.iter (fun d' ->
                 (* Auto-load user modules on `import Foo` / `import Foo.{bar}` etc.
                    Synthesise a dummy module containing just this declaration, run
                    resolve_imports (which finds Foo in the CWD), then process the
                    resulting DMod stubs before the DUse itself. *)
                 (match d' with
                  | March_ast.Ast.DUse _ | March_ast.Ast.DAlias _ ->
                    (* Search CWD and common subdirectories for .march source files. *)
                    let cwd = Sys.getcwd () in
                    let env_lib_paths =
                      match Sys.getenv_opt "MARCH_LIB_PATH" with
                      | None -> []
                      | Some s -> List.filter (fun d -> d <> "") (String.split_on_char ':' s)
                    in
                    let candidates = [cwd; Filename.concat cwd "src"; Filename.concat cwd "lib"] @ env_lib_paths in
                    let search_dir =
                      let mod_name = match d' with
                        | March_ast.Ast.DUse (ud, _) ->
                          (match ud.March_ast.Ast.use_path with
                           | n :: _ -> Some n.March_ast.Ast.txt | [] -> None)
                        | March_ast.Ast.DAlias (ad, _) ->
                          (match ad.March_ast.Ast.alias_path with
                           | n :: _ -> Some n.March_ast.Ast.txt | [] -> None)
                        | _ -> None
                      in
                      match mod_name with
                      | None -> cwd
                      | Some mname ->
                        let fname = March_resolver.Resolver.module_name_to_filename mname in
                        match List.find_opt (fun d -> Sys.file_exists (Filename.concat d fname)) candidates with
                        | Some d -> d
                        | None   -> cwd
                    in
                    let dummy_src = Filename.concat search_dir "_repl_.march" in
                    let dummy_mod = { March_ast.Ast.mod_name  = { txt = "Repl"; span = March_ast.Ast.dummy_span }
                                    ; mod_decls = [d'] } in
                    let (errs, extra_decls, _) =
                      March_resolver.Resolver.resolve_imports ~auto_discover:false
                        ~on_warning:print_file_diag ~source_file:dummy_src dummy_mod in
                    report_stdlib_module_errors ~report:print_file_diag errs;
                    List.iter (fun decl ->
                      make_room_for ~env ~tc_env ~stop_jit decl;
                      (* Register user modules with Module_registry so qualified
                         accesses (`MyMod.foo`) resolve. *)
                      (match decl with
                       | March_ast.Ast.DMod (name, _, body_decls, _) ->
                         let exports = March_modules.Module_registry.extract_exports
                           name.March_ast.Ast.txt body_decls in
                         March_modules.Module_registry.register
                           name.March_ast.Ast.txt exports
                       | _ -> ());
                      let ictx = March_errors.Errors.create () in
                      let itc  = { !tc_env with errors = ictx } in
                      let ntc  = March_typecheck.Typecheck.check_decl itc decl in
                      if not (March_errors.Errors.has_errors ictx) then begin
                        (try
                           env    := March_eval.Eval.eval_decl !env decl;
                           March_eval.Eval.install_global_tail !env;
                           tc_env := { ntc with errors = March_errors.Errors.create () }
                         with _ -> ());
                        jit_register_mod jit_ctx ~tc_env:itc decl
                      end
                    ) extra_decls
                  | _ -> ());
                 let input_ctx = March_errors.Errors.create () in
                 let input_tc  = { !tc_env with errors = input_ctx } in
                 let new_tc    = March_typecheck.Typecheck.check_decl input_tc d' in
                 repl_check_caps ~stdlib_decls ~prior_mods:!accepted_mods
                   ~src:(Buffer.contents buf) input_ctx d';
                 let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
                 if tc_ok then session_decls := d :: !session_decls;
                 (if tc_ok then match d', jit_ctx with
                    | March_ast.Ast.DMod _, _ -> accepted_mods := !accepted_mods @ [ d' ]
                    | March_ast.Ast.DUse (ud, _), Some jit -> March_jit.Repl_jit.register_use jit ud
                    | _ -> ());
                 report_no_alloc_unchecked input_ctx d';
                 (* In debug mode, skip typecheck gate — the eval env has
                    bindings the typechecker doesn't know about. *)
                 if not is_debug then
                   List.iter print_diag (March_errors.Errors.sorted input_ctx);
                 if tc_ok || is_debug then
                   (try
                      (match jit_ctx with
                      | Some jit when (not !actors_declared)
                                    && (match d' with March_ast.Ast.DFn _ -> true | _ -> false) ->
                        let bind_name =
                          jit_prompt_fn_decl jit ~source:src ~tc_env ~tc_ok ~new_tc d' in
                        if not scroll_mode then Printf.printf "val %s = <fn>\n%!" bind_name
                      | Some jit when (not !actors_declared)
                                    && (match d' with
                                        | March_ast.Ast.DLet (_, b, _) ->
                                          (match b.bind_pat with March_ast.Ast.PatVar _ -> true | _ -> false)
                                        | _ -> false) ->
                        (* JIT path for simple let bindings: compile value to a global
                           so later expressions can reference the name across module boundaries. *)
                        let bind_name = match d' with
                          | March_ast.Ast.DLet (_, b, _) ->
                            (match b.bind_pat with March_ast.Ast.PatVar n -> n.txt | _ -> assert false)
                          | _ -> assert false
                        in
                        let m = match d' with
                          | March_ast.Ast.DLet (_, b, _) -> wrap_let_as_module b
                          | _ -> assert false
                        in
                        (* The compiled binding is the binding: the interpreter
                           evaluates the right-hand side only when the JIT
                           cannot compile it, so its effects happen once. *)
                        let jit_ok =
                          (try March_jit.Repl_jit.run_decl jit ~tc_env:!tc_env ~is_fn_decl:false ~bind_name m; true
                           with Failure _ -> false) in
                        if not jit_ok then begin
                          env := March_eval.Eval.eval_prompt_decl !env d';
                          March_eval.Eval.install_global_tail !env
                        end;
                        if tc_ok then
                          tc_env := { new_tc with errors = March_errors.Errors.create () };
                        if not scroll_mode then begin
                          let vstr =
                            if jit_ok then jit_binding_text jit ~tc_env:!tc_env bind_name
                            else match List.assoc_opt bind_name !env with
                              | Some v -> March_eval.Eval.value_to_string v
                              | None -> "?"
                          in
                          Printf.printf "val %s = %s\n%!" bind_name vstr
                        end
                      | _ ->
                        env := March_eval.Eval.eval_prompt_decl !env d';
                        March_eval.Eval.install_global_tail !env;
                        if tc_ok then
                          tc_env := { new_tc with errors = March_errors.Errors.create () };
                        (match d' with
                         | March_ast.Ast.DActor _ -> actors_declared := true
                         | _ -> ());
                        (* Notify the JIT about any user-declared types so
                           subsequent run_expr can pretty-print user ADTs. *)
                        (match jit_ctx, d' with
                         | Some jit, (March_ast.Ast.DType _ | March_ast.Ast.DAlwaysLinearType _
                                     | March_ast.Ast.DTransitions _) ->
                           March_jit.Repl_jit.register_user_type_decl jit d'
                         | _ -> ());
                        (* A module typed at the prompt. *)
                        if tc_ok then jit_register_mod jit_ctx ~tc_env:input_tc d';
                        if not scroll_mode then
                        (match d' with
                         | March_ast.Ast.DFn (def, _) ->
                           Printf.printf "val %s = <fn>\n%!" def.fn_name.txt
                         | March_ast.Ast.DLet (_, b, _) ->
                           (match b.bind_pat with
                            | March_ast.Ast.PatVar n ->
                              let vstr = match List.assoc_opt n.txt !env with
                                | Some v -> March_eval.Eval.value_to_string v
                                | None -> "?"
                              in
                              Printf.printf "val %s = %s\n%!" n.txt vstr
                            | _ -> Printf.printf "val _ = ...\n%!")
                         | March_ast.Ast.DActor (_, name, _, _) ->
                           Printf.printf "val %s = <actor>\n%!" name.txt
                         | _ -> ()))
                    with
                    | March_eval.Eval.Eval_error msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "runtime error: %s\n%!" msg
                    | March_eval.Eval.Match_failure msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "match failure: %s\n%!" msg
                    | March_jit.Repl_jit.Fragment_panicked msg ->
                      Printf.eprintf "runtime error: %s\n%!" msg
                    | Failure msg ->
                      Printf.eprintf "jit error: %s\n%!" msg
                    | exn ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "error: %s\n%!" (Printexc.to_string exn)))
               | Some (March_ast.Ast.ReplExpr e) ->
                 (* Intercept h(name) before typecheck — h is a REPL-only doc lookup *)
                 let rec doc_key_of = function
                   | March_ast.Ast.EVar { txt; _ } -> Some txt
                   | March_ast.Ast.ECon ({ txt; _ }, [], _) -> Some txt
                   | March_ast.Ast.EField (inner, { txt = field; _ }, _) ->
                     Option.map (fun prefix -> prefix ^ "." ^ field) (doc_key_of inner)
                   | _ -> None
                 in
                 let handled_as_h = match e with
                   | March_ast.Ast.EApp (March_ast.Ast.EVar { txt = "h"; _ }, [arg], _) ->
                     (match doc_key_of arg with
                      | None ->
                        Printf.printf "h: expected a name or qualified name\n%!"; true
                      | Some key ->
                        let result =
                          match March_eval.Eval.lookup_doc key with
                          | Some s -> s
                          | None   -> Printf.sprintf "No documentation for %s" key
                        in
                        Printf.printf "%s\n%!" result; true)
                   | _ -> false
                 in
                 if not handled_as_h then
                 let e' = March_desugar.Desugar.desugar_expr e in
                 let input_ctx = March_errors.Errors.create () in
                 let input_tc  = { !tc_env with errors = input_ctx } in
                 let inferred  = March_typecheck.Typecheck.infer_repl_expr input_tc e' in
                 let ty_str    = March_typecheck.Typecheck.pp_ty
                   (March_typecheck.Typecheck.repr inferred) in
                 let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
                 if not is_debug then
                   List.iter print_diag (March_errors.Errors.sorted input_ctx);
                 if (not tc_ok) && (not is_debug) then
                   Printf.eprintf "note: inferred type was %s\n%!" ty_str
                 else
                   (* Interpreter fallback: used when JIT is unavailable or when
                      JIT compilation fails (e.g. codegen bug for a specific builtin). *)
                   let eval_via_interp () =
                     let v = March_eval.Eval.eval_expr !env e' in
                     let vs = March_eval.Eval.value_to_string_pretty v in
                     if not scroll_mode && not (quiet_cap_ok ty_str vs) then
                       Printf.printf "= %s\n%!" vs;
                     if not scroll_mode && !show_type then
                       Printf.printf "- : %s\n%!" ty_str;
                     Result_vars.push result_h v ty_str;
                     env    := ("v", v)
                              :: (List.remove_assoc "v" !env);
                     March_eval.Eval.install_global_tail !env;
                     if tc_ok then
                       tc_env := { !tc_env with
                         vars = March_typecheck.Typecheck.StrMap.add "v"
                                  (March_typecheck.Typecheck.Mono inferred) !tc_env.vars }
                   in
                   (try
                      (match jit_ctx with
                      | Some jit when not !actors_declared ->
                        (try
                          let m = wrap_expr_as_module e' in
                          let (_ty, result_str) =
                            March_jit.Repl_jit.run_expr jit ~tc_env:!tc_env m in
                          if not scroll_mode && not (quiet_cap_ok ty_str result_str) then
                            Printf.printf "= %s\n%!" result_str;
                          if !show_type then
                            Printf.printf "- : %s\n%!" ty_str;
                          if tc_ok then
                            tc_env := { !tc_env with
                              vars = March_typecheck.Typecheck.StrMap.add "v"
                                       (March_typecheck.Typecheck.Mono inferred) !tc_env.vars }
                        with Failure _ ->
                          (* JIT compilation failed — fall back to tree-walking interpreter *)
                          eval_via_interp ())
                      | _ ->
                        eval_via_interp ())
                    with
                    | March_eval.Eval.Eval_error msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "runtime error: %s\n%!" msg
                    | March_eval.Eval.Match_failure msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "match failure: %s\n%!" msg
                    | March_jit.Repl_jit.Fragment_panicked msg ->
                      Printf.eprintf "runtime error: %s\n%!" msg
                    | Failure msg ->
                      Printf.eprintf "jit error: %s\n%!" msg
                    | exn ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "error: %s\n%!" (Printexc.to_string exn))
               | Some (March_ast.Ast.ReplLetStar (p, e)) ->
                 let e' = March_desugar.Desugar.desugar_expr e in
                 let input_ctx = March_errors.Errors.create () in
                 let input_tc  = { !tc_env with errors = input_ctx } in
                 let new_tc = March_typecheck.Typecheck.check_letstar_repl input_tc p e' in
                 let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
                 if not is_debug then
                   List.iter print_diag (March_errors.Errors.sorted input_ctx);
                 if tc_ok || is_debug then
                   (try
                      (match March_eval.Eval.letstar_repl_bind !env p e' with
                       | Ok bs ->
                         env := bs @ !env;
                         March_eval.Eval.install_global_tail !env;
                         if tc_ok then
                           tc_env := { new_tc with errors = March_errors.Errors.create () };
                         if not scroll_mode then
                           List.iter (fun (name, value) ->
                             Printf.printf "val %s = %s\n%!"
                               name (March_eval.Eval.value_to_string value)
                           ) bs
                       | Error msg -> Printf.eprintf "error: %s\n%!" msg)
                    with
                    | March_eval.Eval.Eval_error msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "runtime error: %s\n%!" msg
                    | March_eval.Eval.Match_failure msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "match failure: %s\n%!" msg
                    | exn ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "error: %s\n%!" (Printexc.to_string exn))
               | Some (March_ast.Ast.ReplLetQ (p, e)) ->
                 let e' = March_desugar.Desugar.desugar_expr e in
                 let input_ctx = March_errors.Errors.create () in
                 let input_tc  = { !tc_env with errors = input_ctx } in
                 let new_tc = March_typecheck.Typecheck.check_letq_repl input_tc p e' in
                 let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
                 if not is_debug then
                   List.iter print_diag (March_errors.Errors.sorted input_ctx);
                 if tc_ok || is_debug then
                   (try
                      (match March_eval.Eval.eval_expr !env e' with
                       | March_eval.Eval.VCon ("Ok", [v]) ->
                         (match March_eval.Eval.match_pattern v p with
                          | Some bs ->
                            env := bs @ !env;
                            March_eval.Eval.install_global_tail !env;
                            if tc_ok then
                              tc_env := { new_tc with errors = March_errors.Errors.create () };
                            if not scroll_mode then
                              List.iter (fun (name, value) ->
                                Printf.printf "val %s = %s\n%!"
                                  name (March_eval.Eval.value_to_string value)
                              ) bs
                          | None ->
                            Printf.eprintf "match failure: let? pattern did not match Ok value\n%!")
                       | March_eval.Eval.VCon ("Err", [err]) ->
                         Printf.eprintf "error: %s\n%!" (March_eval.Eval.value_to_string err)
                       | other ->
                         Printf.eprintf "runtime error: let? expected Result, got %s\n%!"
                           (March_eval.Eval.value_to_string other))
                    with
                    | March_eval.Eval.Eval_error msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "runtime error: %s\n%!" msg
                    | March_eval.Eval.Match_failure msg ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "match failure: %s\n%!" msg
                    | exn ->
                      March_eval.Eval.clear_march_stack ();
                      Printf.eprintf "error: %s\n%!" (Printexc.to_string exn))));
          (* In scroll mode only :reset and :scroll_done emit the sentinel.
             Regular form evaluation is silent so each cell produces exactly
             one sentinel (from :scroll_done) regardless of how many top-level
             declarations it contains. *)
          if scroll_mode then (
            let t = String.trim src in
            if t = ":reset" || t = ":scroll_done" then
              Printf.printf "%s\n%!" scroll_sentinel
          );
          end;
          (* Drain any values that were tap()ed during evaluation. *)
          List.iter (fun v ->
            let vs = March_eval.Eval.value_to_string_pretty v in
            Printf.printf "tap> %s\n%!" vs
          ) (March_eval.Eval.tap_drain ()))
     with
     | March_lexer.Lexer.Lexer_error msg ->
       Buffer.clear buf; first_line := true;
       Printf.eprintf "lexer error: %s\n%!" msg
     | March_errors.Errors.ParseError (msg, hint, pos) ->
       (* Desugar-time diagnostics (e.g. B6 pipe-into-match) raise ParseError
          outside the parser's own try/with, so they land here rather than
          at the parse-error handler above.  Render the same way the batch
          driver (bin/main.ml) does instead of falling through to a bare
          "internal error: ...". *)
       Buffer.clear buf; first_line := true;
       let rendered =
         March_errors.Errors.render_parse_error_at ~src:!last_src ?hint ~msg pos in
       Printf.eprintf "%s\n%!" rendered
     | exn ->
       Buffer.clear buf; first_line := true;
       Printf.eprintf "internal error: %s\n%!" (Printexc.to_string exn))
  done;
  History.save hist (history_path ())

(** Full TUI REPL loop using notty two-pane layout. *)
let run_tui ?(stdlib_decls=[]) ?(debug_hooks=None) ?(initial_env=None) ?(jit_ctx=(None : March_jit.Repl_jit.t option)) ?(preload_file=None) () =
  let use_jit = jit_ctx <> None && not (interp_requested ()) in
  let jit_ctx = if use_jit then jit_ctx else None in
  let is_debug = debug_hooks <> None in
  let hist     = History.create ~max_size:(history_size ()) in
  History.load hist (history_path ());
  let type_map = Hashtbl.create 64 in
  let base_e  = March_eval.Eval.task_builtins @ March_eval.Eval.base_env in
  let base_tc = March_typecheck.Typecheck.base_env
    (March_errors.Errors.create ()) type_map in
  let content_hash = stdlib_content_hash stdlib_decls in
  let (e0, tc0) = match initial_env with
    | Some e -> (e, base_tc)
    | None   ->
      (match load_cached_tc_env ~content_hash ~type_map with
       | Some cached_tc ->
         let e0 = eval_decls_only base_e stdlib_decls in
         (e0, cached_tc)
       | None ->
         let tc_pre = preregister_stdlib_types base_tc stdlib_decls in
         let (e0, tc0) = load_decls_into_env base_e tc_pre stdlib_decls in
         save_cached_tc_env ~content_hash tc0;
         (e0, tc0))
  in
  maybe_precompile_stdlib ~content_hash jit_ctx ~stdlib_decls ~type_map;
  let jit_ctx =
    if initial_env = None && not is_debug then launch_repl_authority e0 tc0 jit_ctx
    else jit_ctx in
  let env      = ref e0 in
  let tc_env   = ref tc0 in
  let result_h = Result_vars.create () in
  let loaded_file  = ref (None : string option) in
  let accepted_mods : March_ast.Ast.decl list ref = ref [] in
  (* Declarations typed at the prompt or preloaded, newest first, for a later
     `derive` or `satisfy` line ([Desugar.desugar_prompt_decl]). *)
  let session_decls : March_ast.Ast.decl list ref = ref [] in
  let tui          = Tui.create () in
  let inp          = ref Input.empty in
  let comp         = ref CompOff in
  let hist_lines   = ref [] in
  let prompt_num   = ref 1 in
  let running      = ref true in
  let scroll_offset = ref 0 in
  (* Watch expressions: (display_string * parsed_expr) list *)
  let watch_list   : (string * March_ast.Ast.expr) list ref = ref [] in
  (* Auto-type display: when true, print inferred type after each expression. *)
  let show_type    = ref false in
  (* See run_simple: once a DActor is declared, disable JIT paths so the
     interpreter's actor scheduler stays the single source of truth. *)
  let actors_declared = ref false in
  (* scope_baseline: stdlib + preloaded names to hide from the right pane.
     Mutable so that preload can update it after loading project code. *)
  let scope_baseline = ref (if is_debug then base_e else e0) in
  (* Cached right-pane data — recomputed only after Submit/env changes,
     never on plain Redraw keystrokes.  This avoids O(|env|²) work per key. *)
  let cached_scope   = ref ([] : Tui.scope_entry list) in
  let cached_result  = ref (None : (string * string) option) in
  let cached_actors  = ref ([] : March_eval.Eval.actor_info list) in
  let refresh_scope () =
    let (sc, res) = user_scope !env !tc_env result_h ~baseline_env:!scope_baseline in
    cached_scope  := sc;
    cached_result := res;
    cached_actors := March_eval.Eval.list_actors ()
  in
  let base_status  =
    if is_debug then "dbg  :continue  :back/:forward  :where  :goto  :diff  :find  :help"
    else "march  :help  Tab  ↑↓: hist  wheel/PgUp: scroll"
  in

  let render_frame () =
    let prompt =
      if is_debug then Printf.sprintf "dbg(%d)> " !prompt_num
      else Printf.sprintf "march(%d)> " !prompt_num
    in
    let input_img = make_input_img !inp.Input.buffer !inp.Input.cursor in
    (* Show accumulated continuation lines above current input *)
    let cont_imgs = List.map (fun line ->
      let pad_str = String.make (String.length prompt) ' ' in
      Notty.I.(Notty.I.string Notty.A.empty pad_str <|> Highlight.highlight line)
    ) (List.rev !inp.Input.multiline_buf) in
    let transcript = !hist_lines @ cont_imgs in
    let scope         = !cached_scope in
    let result_latest = !cached_result in
    let (comp_items, comp_sel) = match !comp with
      | CompOff -> ([], 0)
      | CompOn { items; sel } -> (items, sel)
    in
    let actors = !cached_actors in
    (* Scroll indicator at the FRONT so it is visible even on narrow terminals *)
    let status =
      if !scroll_offset > 0
      then Printf.sprintf "[↑%d scrolled  PgDn/wheel↓: return  Shift+drag: select]  %s"
             !scroll_offset base_status
      else base_status
    in
    Tui.render tui Tui.{
      history        = transcript;
      input_line     = input_img;
      prompt;
      scope;
      result_latest;
      status;
      completions    = comp_items;
      completion_sel = comp_sel;
      actors;
      scroll_offset  = !scroll_offset;
    }
  in

  let add_line attr s =
    List.iter (fun line ->
      hist_lines := !hist_lines @ [Notty.I.string attr line]
    ) (String.split_on_char '\n' s)
  in

  let add_file_diag (d : March_errors.Errors.diagnostic) =
    let attr = match d.severity with
      | March_errors.Errors.Error -> Notty.A.(fg red)
      | _ -> Notty.A.(fg yellow) in
    add_line attr (March_errors.Errors.headline_with_code d);
    List.iter (add_line Notty.A.empty) d.notes
  in
  let stop_jit () =
    if jit_ctx <> None && not !actors_declared then
      add_line Notty.A.(fg yellow)
        "the JIT does not support a replaced stdlib module yet; running interpreted from here (bind earlier `let`s again)";
    actors_declared := true
  in

  let rec tui_load_decls_list ?on_stall path all_decls =
    let tui_load_one_decl d = tui_load_decls_together [ d ] in
    let on_stall stuck =
      match load_module_cycles ~load_group:tui_load_decls_together stuck with
      | Some rest -> Some rest
      | None -> Option.bind on_stall (fun f -> f tui_load_one_decl stuck) in
    load_in_dependency_order ~on_stall all_decls tui_load_one_decl;
    ignore path
  and tui_load_decls_together decls =
      List.iter (make_room_for ~env ~tc_env ~stop_jit) decls;
      let input_ctx = March_errors.Errors.create () in
      let input_tc  = { !tc_env with errors = input_ctx } in
      let new_tc    = check_together input_tc decls in
      if March_errors.Errors.has_errors input_ctx then
        Some (fun () ->
          List.iter (fun (d : March_errors.Errors.diagnostic) ->
            add_line Notty.A.(fg red)
              (Printf.sprintf "error: %s" d.message)
          ) (March_errors.Errors.sorted input_ctx))
      else begin
        (try
          env := March_eval.Eval.(match decls with [ d ] -> eval_decl !env d | ds -> eval_module_group !env ds);
          March_eval.Eval.install_global_tail !env;
          tc_env := register_module_impls
              { new_tc with errors = March_errors.Errors.create () } decls;
          jit_register_group jit_ctx ~tc_env:input_tc decls;
          List.iter (fun decl -> match jit_ctx, decl with
           | Some _, March_ast.Ast.DMod _ when List.length decls > 1 -> ()
           | Some jit, (March_ast.Ast.DMod _ | March_ast.Ast.DInterface _ | March_ast.Ast.DImpl _) ->
             (try March_jit.Repl_jit.register_module_decl jit ~tc_env:input_tc decl
              with _ -> ())
           | _, March_ast.Ast.DFn _ when not !actors_declared ->
             jit_register_fn jit_ctx ~tc_env:input_tc decl
           | Some jit, March_ast.Ast.DUse (ud, _) -> March_jit.Repl_jit.register_use jit ud
           | _ -> ()) decls
        with _ -> ());
        None
      end
  in

  let tui_parse_file path =
    match (try
      let ic = open_in path in
      let n  = in_channel_length ic in
      let b  = Bytes.create n in
      really_input ic b 0 n;
      close_in ic;
      Some (Bytes.to_string b)
    with Sys_error msg ->
      add_line Notty.A.(fg red) (Printf.sprintf "cannot open: %s" msg); None) with
    | None -> None
    | Some file_src ->
      let lexbuf = Lexing.from_string file_src in
      Lexing.set_filename lexbuf path;
      (match (try
        let m = March_parser.Parse.module_of_lexbuf lexbuf in
        Some (let d = March_desugar.Desugar.desugar_module m in
              { d with March_ast.Ast.mod_decls = March_desugar.Lemma_erase.blank_lemmas d.March_ast.Ast.mod_decls })
      with _ -> add_line Notty.A.(fg red) "parse error in file"; None) with
      | None -> None
      | Some desugared ->
        let (errs, extra_decls, _) =
          March_resolver.Resolver.resolve_imports ~on_warning:add_file_diag
            ~source_file:path desugared in
        report_stdlib_module_errors ~report:add_file_diag errs;
        Some (link_loaded desugared extra_decls))
  in

  (* :load — wraps in DMod so names are qualified (e.g. DbTest.main). *)
  let do_load_file path =
    match March_typecheck.Typecheck_nominal.isolated (fun () -> !load_check path) with
    | Error msg ->
      List.iter (fun l -> add_line Notty.A.(fg red) l) (String.split_on_char '\n' msg)
    | Ok () ->
    match tui_parse_file path with
    | None -> ()
    | Some (desugared, _) when not (check_loaded_module ~report:add_file_diag path desugared) -> ()
    | Some (desugared, extra_decls) ->
      let file_mod =
        March_ast.Ast.DMod (
          desugared.March_ast.Ast.mod_name,
          March_ast.Ast.Public,
          desugared.March_ast.Ast.mod_decls,
          March_ast.Ast.dummy_span)
      in
      tui_load_decls_list path (extra_decls @ [file_mod]);
      add_line Notty.A.(fg green) (Printf.sprintf "loaded %s" path);
      loaded_file := Some path
  in

  (* Preload (forge interactive) — flat so top-level imports open namespaces. *)
  let do_preload_file path =
    match tui_parse_file path with
    | None -> ()
    | Some (desugared, extra_decls) ->
      let mod_name = desugared.March_ast.Ast.mod_name.March_ast.Ast.txt in
      tui_load_decls_list
        ~on_stall:(fun load_now ->
            preload_group_stalled_fns ~mod_name
              ~file_decls:desugared.March_ast.Ast.mod_decls ~load_now)
        path (preload_decls desugared extra_decls);
      session_decls := List.rev_append desugared.March_ast.Ast.mod_decls !session_decls;
      add_line Notty.A.(fg green) (Printf.sprintf "loaded %s" path);
      loaded_file := Some path
  in

  (* After any navigation, show :where and update env + watches. *)
  let [@warning "-26"] nav_context h =
    (match h.dh_frame_env () with Some e -> env := e | None -> ());
    let lines = h.dh_where () in
    (match lines with
     | [] -> ()
     | header :: rest ->
       add_line Notty.A.(fg cyan) header;
       List.iter (add_line Notty.A.empty) rest);
    (* Show watch values *)
    List.iter (fun (label, we) ->
      try
        let v = March_eval.Eval.eval_expr !env we in
        add_line Notty.A.(fg magenta)
          (Printf.sprintf "  ◉ %s = %s" label (March_eval.Eval.value_to_string v))
      with _ ->
        add_line Notty.A.(fg magenta) (Printf.sprintf "  ◉ %s = <not in scope>" label)
    ) !watch_list
  in

  (* Redirect stdout to a pipe during [f ()], add captured lines to transcript.
     Notty already dup'd its terminal fd at create time, so redirecting fd 1
     here does not interfere with rendering. *)
  let capture_stdout f =
    flush stdout;
    let (pipe_r, pipe_w) = Unix.pipe () in
    let saved_fd = Unix.dup Unix.stdout in
    Unix.dup2 pipe_w Unix.stdout;
    Unix.close pipe_w;
    let result = (try Ok (f ()) with exn -> Error exn) in
    flush stdout;
    Unix.dup2 saved_fd Unix.stdout;
    Unix.close saved_fd;
    let buf = Buffer.create 256 in
    let tmp = Bytes.create 4096 in
    (try while true do
      let n = Unix.read pipe_r tmp 0 (Bytes.length tmp) in
      if n = 0 then raise Exit
      else Buffer.add_subbytes buf tmp 0 n
    done with Exit -> ());
    Unix.close pipe_r;
    let captured = Buffer.contents buf in
    List.iter (fun line -> if line <> "" then add_line Notty.A.empty line)
      (String.split_on_char '\n' captured);
    match result with
    | Ok v    -> v
    | Error e -> raise e
  in

  let add_diag (diag : March_errors.Errors.diagnostic) =
    let (label, attr) = match diag.severity with
      | March_errors.Errors.Error   -> ("error",   Notty.A.(fg red))
      | March_errors.Errors.Warning -> ("warning", Notty.A.(fg yellow))
      | March_errors.Errors.Hint    -> ("hint",    Notty.A.(fg blue))
    in
    add_line attr (Printf.sprintf "%s: %s" label diag.message);
    List.iter (fun note ->
      add_line Notty.A.empty (Printf.sprintf "note: %s" note)) diag.notes
  in

  let process_src src =
    (match parse_repl_input src
             ~report:(fun rendered ->
               List.iter (add_line Notty.A.(fg red))
                 (String.split_on_char '\n' rendered)) with
    | None | Some March_ast.Ast.ReplEOF -> ()
    | Some (March_ast.Ast.ReplDecl d) ->
      let expand_ctx = March_errors.Errors.create () in
      let expanded = desugar_prompt_decl ~errors:expand_ctx
          ~session:!session_decls d in
      List.iter add_diag (March_errors.Errors.sorted expand_ctx);
      expanded |> List.iter (fun d' ->
      (* Auto-load user modules on `import Foo` typed directly in the REPL. *)
      (match d' with
       | March_ast.Ast.DUse _ | March_ast.Ast.DAlias _ ->
         let cwd = Sys.getcwd () in
         let env_lib_paths =
           match Sys.getenv_opt "MARCH_LIB_PATH" with
           | None -> []
           | Some s -> List.filter (fun d -> d <> "") (String.split_on_char ':' s)
         in
         let candidates = [cwd; Filename.concat cwd "src"; Filename.concat cwd "lib"] @ env_lib_paths in
         let search_dir =
           let mod_name = match d' with
             | March_ast.Ast.DUse (ud, _) ->
               (match ud.March_ast.Ast.use_path with
                | n :: _ -> Some n.March_ast.Ast.txt | [] -> None)
             | March_ast.Ast.DAlias (ad, _) ->
               (match ad.March_ast.Ast.alias_path with
                | n :: _ -> Some n.March_ast.Ast.txt | [] -> None)
             | _ -> None
           in
           match mod_name with
           | None -> cwd
           | Some mname ->
             let fname = March_resolver.Resolver.module_name_to_filename mname in
             match List.find_opt (fun d -> Sys.file_exists (Filename.concat d fname)) candidates with
             | Some d -> d | None -> cwd
         in
         let dummy_src = Filename.concat search_dir "_repl_.march" in
         let dummy_mod = { March_ast.Ast.mod_name = { txt = "Repl"; span = March_ast.Ast.dummy_span }
                         ; mod_decls = [d'] } in
         let (errs, extra_decls, _) =
           March_resolver.Resolver.resolve_imports ~auto_discover:false
             ~on_warning:add_file_diag ~source_file:dummy_src dummy_mod in
         report_stdlib_module_errors ~report:add_file_diag errs;
         List.iter (fun decl ->
           make_room_for ~env ~tc_env ~stop_jit decl;
           (* Register user modules with Module_registry so qualified accesses
              (`MyMod.foo`) resolve.  Without this, check_decl successfully adds
              MyMod to tc_env.vars but Module_registry.ensure_loaded still misses
              it (it only knows stdlib dirs), so `MyMod.foo` fails with
              "Unknown module `MyMod`". *)
           (match decl with
            | March_ast.Ast.DMod (name, _, body_decls, _) ->
              let exports = March_modules.Module_registry.extract_exports
                name.March_ast.Ast.txt body_decls in
              March_modules.Module_registry.register
                name.March_ast.Ast.txt exports
            | _ -> ());
           let ictx = March_errors.Errors.create () in
           let itc  = { !tc_env with errors = ictx } in
           let ntc  = March_typecheck.Typecheck.check_decl itc decl in
           if not (March_errors.Errors.has_errors ictx) then begin
             (try env    := March_eval.Eval.eval_decl !env decl;
                  March_eval.Eval.install_global_tail !env;
                  tc_env := { ntc with errors = March_errors.Errors.create () }
              with _ -> ());
             jit_register_mod jit_ctx ~tc_env:itc decl
           end
         ) extra_decls
       | _ -> ());
      let input_ctx = March_errors.Errors.create () in
      let input_tc  = { !tc_env with errors = input_ctx } in
      let new_tc    = March_typecheck.Typecheck.check_decl input_tc d' in
      repl_check_caps ~stdlib_decls ~prior_mods:!accepted_mods
        ~src input_ctx d';
      let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
      if tc_ok then session_decls := d :: !session_decls;
      (if tc_ok then match d', jit_ctx with
         | March_ast.Ast.DMod _, _ -> accepted_mods := !accepted_mods @ [ d' ]
         | March_ast.Ast.DUse (ud, _), Some jit -> March_jit.Repl_jit.register_use jit ud
         | _ -> ());
      report_no_alloc_unchecked input_ctx d';
      if not is_debug then
        List.iter add_diag (March_errors.Errors.sorted input_ctx);
      if tc_ok || is_debug then
        (try
           (match jit_ctx with
           | Some jit when (not !actors_declared)
                        && (match d' with March_ast.Ast.DFn _ -> true | _ -> false) ->
             let bind_name =
               jit_prompt_fn_decl jit ~source:src ~tc_env ~tc_ok ~new_tc d' in
             add_line Notty.A.empty (Printf.sprintf "val %s = <fn>" bind_name)
           | Some jit when (not !actors_declared)
                        && (match d' with
                            | March_ast.Ast.DLet (_, b, _) ->
                              (match b.bind_pat with March_ast.Ast.PatVar _ -> true | _ -> false)
                            | _ -> false) ->
             (* JIT path for simple let bindings: compile value to a global. *)
             let bind_name = match d' with
               | March_ast.Ast.DLet (_, b, _) ->
                 (match b.bind_pat with March_ast.Ast.PatVar n -> n.txt | _ -> assert false)
               | _ -> assert false
             in
             let m = match d' with
               | March_ast.Ast.DLet (_, b, _) -> wrap_let_as_module b
               | _ -> assert false
             in
             (* As the line REPL: the interpreter runs the binding only when
                the JIT cannot compile it. *)
             let jit_ok =
               (try March_jit.Repl_jit.run_decl jit ~tc_env:!tc_env ~is_fn_decl:false ~bind_name m; true
                with Failure _ -> false) in
             if not jit_ok then begin
               env := capture_stdout (fun () -> March_eval.Eval.eval_prompt_decl !env d');
               March_eval.Eval.install_global_tail !env
             end;
             if tc_ok then
               tc_env := { new_tc with errors = March_errors.Errors.create () };
             let vstr =
               if jit_ok then jit_binding_text jit ~tc_env:!tc_env bind_name
               else match List.assoc_opt bind_name !env with
                 | Some v -> March_eval.Eval.value_to_string v
                 | None -> "?"
             in
             add_line Notty.A.empty (Printf.sprintf "val %s = %s" bind_name vstr)
           | _ ->
             env := capture_stdout (fun () -> March_eval.Eval.eval_prompt_decl !env d');
             March_eval.Eval.install_global_tail !env;
             if tc_ok then
               tc_env := { new_tc with errors = March_errors.Errors.create () };
             (match d' with
              | March_ast.Ast.DActor _ -> actors_declared := true
              | _ -> ());
             (match jit_ctx, d' with
              | Some jit, (March_ast.Ast.DType _ | March_ast.Ast.DAlwaysLinearType _
                          | March_ast.Ast.DTransitions _) ->
                March_jit.Repl_jit.register_user_type_decl jit d'
              | _ -> ());
             (* A module typed at the prompt. *)
             if tc_ok then jit_register_mod jit_ctx ~tc_env:input_tc d';
             let out = match d' with
               | March_ast.Ast.DFn (def, _) ->
                 Printf.sprintf "val %s = <fn>" def.fn_name.txt
               | March_ast.Ast.DLet (_, b, _) ->
                 (match b.bind_pat with
                  | March_ast.Ast.PatVar n ->
                    let vstr = match List.assoc_opt n.txt !env with
                      | Some v -> March_eval.Eval.value_to_string v
                      | None -> "?"
                    in
                    Printf.sprintf "val %s = %s" n.txt vstr
                  | _ -> "val _ = ...")
               | March_ast.Ast.DActor (_, name, _, _) ->
                 Printf.sprintf "val %s = <actor>" name.txt
               | _ -> ""
             in
             if out <> "" then add_line Notty.A.empty out)
         with
         | March_eval.Eval.Eval_error msg ->
           March_eval.Eval.clear_march_stack ();
           add_line Notty.A.(fg red) (Printf.sprintf "runtime error: %s" msg)
         | March_eval.Eval.Match_failure msg ->
           March_eval.Eval.clear_march_stack ();
           add_line Notty.A.(fg red) (Printf.sprintf "match failure: %s" msg)
         | Failure msg ->
           add_line Notty.A.(fg red) (Printf.sprintf "jit error: %s" msg)
         | exn ->
           add_line Notty.A.(fg red) (Printf.sprintf "error: %s" (Printexc.to_string exn))))
    | Some (March_ast.Ast.ReplExpr e) ->
      (* Intercept h(name) before typecheck — h is a REPL-only doc lookup *)
      let rec doc_key_of = function
        | March_ast.Ast.EVar { txt; _ } -> Some txt
        | March_ast.Ast.ECon ({ txt; _ }, [], _) -> Some txt
        | March_ast.Ast.EField (inner, { txt = field; _ }, _) ->
          Option.map (fun prefix -> prefix ^ "." ^ field) (doc_key_of inner)
        | _ -> None
      in
      let handled_as_h = match e with
        | March_ast.Ast.EApp (March_ast.Ast.EVar { txt = "h"; _ }, [arg], _) ->
          (match doc_key_of arg with
           | None ->
             add_line Notty.A.(fg yellow) "h: expected a name or qualified name"; true
           | Some key ->
             let result =
               match March_eval.Eval.lookup_doc key with
               | Some s -> s
               | None   -> Printf.sprintf "No documentation for %s" key
             in
             add_line Notty.A.empty result; true)
        | _ -> false
      in
      if not handled_as_h then
      let e' = March_desugar.Desugar.desugar_expr e in
      let input_ctx = March_errors.Errors.create () in
      let input_tc  = { !tc_env with errors = input_ctx } in
      let inferred  = March_typecheck.Typecheck.infer_repl_expr input_tc e' in
      let ty_str    = March_typecheck.Typecheck.pp_ty
        (March_typecheck.Typecheck.repr inferred) in
      let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
      if not is_debug then
        List.iter (fun (diag : March_errors.Errors.diagnostic) ->
          let (label, attr) = match diag.severity with
            | March_errors.Errors.Error   -> ("error",   Notty.A.(fg red))
            | March_errors.Errors.Warning -> ("warning", Notty.A.(fg yellow))
            | March_errors.Errors.Hint    -> ("hint",    Notty.A.(fg blue))
          in
          add_line attr (Printf.sprintf "%s: %s" label diag.message);
          List.iter (fun note ->
            add_line Notty.A.empty (Printf.sprintf "note: %s" note)) diag.notes
        ) (March_errors.Errors.sorted input_ctx);
      if (not tc_ok) && (not is_debug) then
        add_line Notty.A.empty (Printf.sprintf "note: inferred type was %s" ty_str)
      else
        (try
           (match jit_ctx with
           | Some jit when not !actors_declared ->
             let m = wrap_expr_as_module e' in
             let (_ty, result_str) =
               March_jit.Repl_jit.run_expr jit ~tc_env:!tc_env m in
             add_line Notty.A.(fg green) (Printf.sprintf "= %s" result_str);
             if !show_type then
               add_line Notty.A.(fg cyan) (Printf.sprintf "- : %s" ty_str);
             if tc_ok then
               tc_env := { !tc_env with
                 vars = March_typecheck.Typecheck.StrMap.add "v"
                          (March_typecheck.Typecheck.Mono inferred) !tc_env.vars }
           | _ ->
             let v = capture_stdout (fun () -> March_eval.Eval.eval_expr !env e') in
             let vs = March_eval.Eval.value_to_string_pretty v in
             add_line Notty.A.(fg green) (Printf.sprintf "= %s" vs);
             if !show_type then
               add_line Notty.A.(fg cyan) (Printf.sprintf "- : %s" ty_str);
             Result_vars.push result_h v ty_str;
             env    := ("v", v) :: (List.remove_assoc "v" !env);
             March_eval.Eval.install_global_tail !env;
             if tc_ok then
               tc_env := { !tc_env with
                 vars = March_typecheck.Typecheck.StrMap.add "v"
                          (March_typecheck.Typecheck.Mono inferred) !tc_env.vars })
         with
         | March_eval.Eval.Eval_error msg ->
           March_eval.Eval.clear_march_stack ();
           add_line Notty.A.(fg red) (Printf.sprintf "runtime error: %s" msg)
         | March_eval.Eval.Match_failure msg ->
           March_eval.Eval.clear_march_stack ();
           add_line Notty.A.(fg red) (Printf.sprintf "match failure: %s" msg)
         | Failure msg ->
           add_line Notty.A.(fg red) (Printf.sprintf "jit error: %s" msg)
         | exn ->
           add_line Notty.A.(fg red) (Printf.sprintf "error: %s" (Printexc.to_string exn)))
  | Some (March_ast.Ast.ReplLetStar (p, e)) ->
    let e' = March_desugar.Desugar.desugar_expr e in
    let input_ctx = March_errors.Errors.create () in
    let input_tc  = { !tc_env with errors = input_ctx } in
    let new_tc = March_typecheck.Typecheck.check_letstar_repl input_tc p e' in
    let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
    if not is_debug then
      List.iter (fun (diag : March_errors.Errors.diagnostic) ->
        let (label, attr) = match diag.severity with
          | March_errors.Errors.Error   -> ("error",   Notty.A.(fg red))
          | March_errors.Errors.Warning -> ("warning", Notty.A.(fg yellow))
          | March_errors.Errors.Hint    -> ("hint",    Notty.A.(fg blue))
        in
        add_line attr (Printf.sprintf "%s: %s" label diag.message);
        List.iter (fun note ->
          add_line Notty.A.empty (Printf.sprintf "note: %s" note)) diag.notes
      ) (March_errors.Errors.sorted input_ctx);
    if tc_ok || is_debug then
      (try
         (match March_eval.Eval.letstar_repl_bind !env p e' with
          | Ok bs ->
            env := bs @ !env;
            March_eval.Eval.install_global_tail !env;
            if tc_ok then
              tc_env := { new_tc with errors = March_errors.Errors.create () };
            List.iter (fun (name, value) ->
              add_line Notty.A.empty
                (Printf.sprintf "val %s = %s" name
                   (March_eval.Eval.value_to_string value))
            ) bs
          | Error msg -> add_line Notty.A.(fg red) (Printf.sprintf "error: %s" msg))
       with
       | March_eval.Eval.Eval_error msg ->
         March_eval.Eval.clear_march_stack ();
         add_line Notty.A.(fg red) (Printf.sprintf "runtime error: %s" msg)
       | March_eval.Eval.Match_failure msg ->
         March_eval.Eval.clear_march_stack ();
         add_line Notty.A.(fg red) (Printf.sprintf "match failure: %s" msg)
       | exn ->
         March_eval.Eval.clear_march_stack ();
         add_line Notty.A.(fg red) (Printf.sprintf "error: %s" (Printexc.to_string exn)))
  | Some (March_ast.Ast.ReplLetQ (p, e)) ->
    let e' = March_desugar.Desugar.desugar_expr e in
    let input_ctx = March_errors.Errors.create () in
    let input_tc  = { !tc_env with errors = input_ctx } in
    let new_tc = March_typecheck.Typecheck.check_letq_repl input_tc p e' in
    let tc_ok = not (March_errors.Errors.has_errors input_ctx) in
    if not is_debug then
      List.iter (fun (diag : March_errors.Errors.diagnostic) ->
        let (label, attr) = match diag.severity with
          | March_errors.Errors.Error   -> ("error",   Notty.A.(fg red))
          | March_errors.Errors.Warning -> ("warning", Notty.A.(fg yellow))
          | March_errors.Errors.Hint    -> ("hint",    Notty.A.(fg blue))
        in
        add_line attr (Printf.sprintf "%s: %s" label diag.message);
        List.iter (fun note ->
          add_line Notty.A.empty (Printf.sprintf "note: %s" note)) diag.notes
      ) (March_errors.Errors.sorted input_ctx);
    if tc_ok || is_debug then
      (try
         (match March_eval.Eval.eval_expr !env e' with
          | March_eval.Eval.VCon ("Ok", [v]) ->
            (match March_eval.Eval.match_pattern v p with
             | Some bs ->
               env := bs @ !env;
               March_eval.Eval.install_global_tail !env;
               if tc_ok then
                 tc_env := { new_tc with errors = March_errors.Errors.create () };
               List.iter (fun (name, value) ->
                 add_line Notty.A.empty
                   (Printf.sprintf "val %s = %s" name
                      (March_eval.Eval.value_to_string value))
               ) bs
             | None ->
               add_line Notty.A.(fg red)
                 "match failure: let? pattern did not match Ok value")
          | March_eval.Eval.VCon ("Err", [err]) ->
            add_line Notty.A.(fg red)
              (Printf.sprintf "error: %s" (March_eval.Eval.value_to_string err))
          | other ->
            add_line Notty.A.(fg red)
              (Printf.sprintf "runtime error: let? expected Result, got %s"
                 (March_eval.Eval.value_to_string other)))
       with
       | March_eval.Eval.Eval_error msg ->
         March_eval.Eval.clear_march_stack ();
         add_line Notty.A.(fg red) (Printf.sprintf "runtime error: %s" msg)
       | March_eval.Eval.Match_failure msg ->
         March_eval.Eval.clear_march_stack ();
         add_line Notty.A.(fg red) (Printf.sprintf "match failure: %s" msg)
       | exn ->
         March_eval.Eval.clear_march_stack ();
         add_line Notty.A.(fg red) (Printf.sprintf "error: %s" (Printexc.to_string exn))))
  in

  let dispatch_action action =
    (match action with
     | Input.EOF -> running := false
     | Input.Submit src ->
       comp := CompOff;
       scroll_offset := 0;
       (* Add submitted input to transcript *)
       let prompt = Printf.sprintf "march(%d)> " !prompt_num in
       let src_lines = String.split_on_char '\n' src in
       List.iteri (fun i line ->
         let pfx =
           if i = 0 then Notty.I.string Notty.A.(st bold ++ fg blue) prompt
           else Notty.I.string Notty.A.empty (String.make (String.length prompt) ' ')
         in
         hist_lines := !hist_lines @ [Notty.I.(pfx <|> Highlight.highlight line)]
       ) src_lines;
       History.add hist src;
       History.reset_pos hist;
       incr prompt_num;
       inp := Input.empty;
       (* Dispatch to command handler or process_src *)
       (match String.trim src with
        | ":quit" | ":q" -> if is_debug then exit 0 else running := false
        | ":continue" | ":c" when is_debug -> running := false
        | ":where" | ":w" when is_debug ->
          (match debug_hooks with
           | Some h ->
             let lines = h.dh_where () in
             (match lines with
              | [] -> ()
              | header :: rest ->
                add_line Notty.A.(fg cyan) header;
                List.iter (add_line Notty.A.empty) rest)
           | None -> ())
        | ":stack" | ":sk" when is_debug ->
          (match debug_hooks with
           | Some h -> List.iter (add_line Notty.A.empty) (h.dh_stack ())
           | None -> ())
        | ":trace" | ":t" when is_debug ->
          (match debug_hooks with
           | Some h -> List.iter (add_line Notty.A.empty) (h.dh_trace 10)
           | None -> ())
        | ":replay" | ":r" when is_debug ->
          (match debug_hooks with
           | Some h ->
             (match h.dh_replay !env with
              | None   -> add_line Notty.A.(fg yellow) "[replay] Done (exception or no frame)."
              | Some v -> add_line Notty.A.(fg green)
                            (Printf.sprintf "[replay] Result: %s"
                               (March_eval.Eval.value_to_string_pretty v)))
           | None -> ())
        | ":actors" when is_debug ->
          (match debug_hooks with
           | Some h -> List.iter (add_line Notty.A.empty) (h.dh_actors ())
           | None -> ())
        | ":watches" when is_debug ->
          if !watch_list = [] then
            add_line Notty.A.(fg yellow) "(no watch expressions)"
          else
            List.iter (fun (label, _) ->
              add_line Notty.A.(fg magenta) (Printf.sprintf "  ◉ %s" label)
            ) !watch_list
        | s when is_debug && String.length s > 7 && String.sub s 0 7 = ":watch " ->
          let expr_src = String.trim (String.sub s 7 (String.length s - 7)) in
          let lexbuf = Lexing.from_string expr_src in
          (match (try Some (March_parser.Parse.repl_input_of_lexbuf lexbuf)
                  with _ -> None) with
           | Some (March_ast.Ast.ReplExpr e) ->
             let e' = March_desugar.Desugar.desugar_expr e in
             watch_list := !watch_list @ [(expr_src, e')];
             add_line Notty.A.(fg magenta) (Printf.sprintf "Watch added: %s" expr_src)
           | _ -> add_line Notty.A.(fg red) "parse error in watch expression")
        | s when is_debug && String.length s > 9 && String.sub s 0 9 = ":unwatch " ->
          let label = String.trim (String.sub s 9 (String.length s - 9)) in
          let before = List.length !watch_list in
          watch_list := List.filter (fun (l, _) -> l <> label) !watch_list;
          if List.length !watch_list < before then
            add_line Notty.A.(fg magenta) (Printf.sprintf "Removed watch: %s" label)
          else
            add_line Notty.A.(fg yellow) (Printf.sprintf "No watch named: %s" label)
        | s when is_debug && String.length s > 7 && String.sub s 0 7 = ":actor " ->
          (match debug_hooks with
           | Some h ->
             let rest = String.trim (String.sub s 7 (String.length s - 7)) in
             (try
               let parts = List.filter (fun x -> x <> "")
                 (String.split_on_char ' ' rest) in
               let (pid, goto_msg) = match parts with
                 | [p] -> (int_of_string p, None)
                 | [p; m] -> (int_of_string p, Some (int_of_string m))
                 | _ -> raise (Failure "")
               in
               List.iter (add_line Notty.A.empty) (h.dh_actor pid goto_msg);
               (match goto_msg with
                | Some _ -> nav_context h
                | None -> ())
             with _ -> add_line Notty.A.(fg red) "usage: :actor <pid> [msg_n]")
           | None -> ())
        | s when is_debug && String.length s >= 6 && String.sub s 0 5 = ":back" ->
          (match debug_hooks with
           | Some h ->
             let n = (try int_of_string (String.trim (String.sub s 5 (String.length s - 5)))
                      with _ -> 1) in
             let _pos = h.dh_back n in
             nav_context h
           | None -> ())
        | ":step" | ":s" when is_debug ->
          (match debug_hooks with
           | Some h ->
             let _pos = h.dh_forward 1 in
             nav_context h
           | None -> ())
        | s when is_debug && String.length s >= 9 && String.sub s 0 8 = ":forward" ->
          (match debug_hooks with
           | Some h ->
             let n = (try int_of_string (String.trim (String.sub s 8 (String.length s - 8)))
                      with _ -> 1) in
             let _pos = h.dh_forward n in
             nav_context h
           | None -> ())
        | s when is_debug && String.length s >= 6 && String.sub s 0 6 = ":goto " ->
          (match debug_hooks with
           | Some h ->
             let n = (try int_of_string (String.trim (String.sub s 6 (String.length s - 6)))
                      with _ -> 0) in
             let _pos = h.dh_goto n in
             nav_context h
           | None -> ())
        | s when is_debug && String.length s >= 7 && String.sub s 0 7 = ":trace " ->
          (match debug_hooks with
           | Some h ->
             let n = (try int_of_string (String.trim (String.sub s 6 (String.length s - 6)))
                      with _ -> 10) in
             List.iter (add_line Notty.A.empty) (h.dh_trace n)
           | None -> ())
        | s when is_debug && String.trim s = ":diff" ->
          (match debug_hooks with
           | Some h ->
             let baseline = List.map fst e0 in
             List.iter (add_line Notty.A.empty) (h.dh_diff 1 baseline)
           | None -> ())
        | s when is_debug && String.length s >= 6 && String.sub s 0 6 = ":diff " ->
          (match debug_hooks with
           | Some h ->
             let n = (try int_of_string (String.trim (String.sub s 6 (String.length s - 6)))
                      with _ -> 1) in
             let baseline = List.map fst e0 in
             List.iter (add_line Notty.A.empty) (h.dh_diff n baseline)
           | None -> ())
        | s when is_debug && String.length s > 6 && String.sub s 0 6 = ":find " ->
          (match debug_hooks with
           | Some h ->
             let expr_src = String.trim (String.sub s 6 (String.length s - 6)) in
             let lexbuf = Lexing.from_string expr_src in
             (match (try Some (March_parser.Parse.repl_input_of_lexbuf lexbuf)
                     with _ -> None) with
              | Some (March_ast.Ast.ReplExpr e) ->
                let e' = March_desugar.Desugar.desugar_expr e in
                add_line Notty.A.(fg yellow) "Searching...";
                let pred frame_env =
                  match March_eval.Eval.eval_expr frame_env e' with
                  | March_eval.Eval.VBool b -> b
                  | _ -> false
                in
                (match h.dh_find pred with
                 | None -> add_line Notty.A.(fg yellow) "Not found."
                 | Some idx ->
                   add_line Notty.A.(fg green) (Printf.sprintf "Found at frame %d." idx);
                   nav_context h)
              | _ -> add_line Notty.A.(fg red) "parse error in :find expression")
           | None -> ())
        | s when is_debug && String.length s > 7 && String.sub s 0 7 = ":tsave " ->
          (match debug_hooks with
           | Some h ->
             let path = String.trim (String.sub s 7 (String.length s - 7)) in
             (match h.dh_save_trace path with
              | Ok () ->
                add_line Notty.A.(fg green) (Printf.sprintf "Trace saved to %s." path)
              | Error msg ->
                add_line Notty.A.(fg red) (Printf.sprintf "error: %s" msg))
           | None -> ())
        | s when is_debug && String.length s > 7 && String.sub s 0 7 = ":tload " ->
          (match debug_hooks with
           | Some h ->
             let path = String.trim (String.sub s 7 (String.length s - 7)) in
             (match h.dh_load_trace path with
              | Ok () ->
                add_line Notty.A.(fg green) (Printf.sprintf "Trace loaded from %s." path);
                nav_context h
              | Error msg ->
                add_line Notty.A.(fg red) (Printf.sprintf "error: %s" msg))
           | None -> ())
        | ":env" ->
          (* In debug mode filter by e0 (the breakpoint env) so we only show
             bindings added in this REPL session, not the entire program state.
             The scope panel already shows all program variables. *)
          let env_baseline = if is_debug then e0 else March_eval.Eval.base_env in
          let lines = List.filter_map (fun (k, v) ->
            if List.mem_assoc k env_baseline then None
            else Some (Printf.sprintf "  %s = %s" k
              (March_eval.Eval.value_to_string v))
          ) !env in
          if lines = [] then
            add_line Notty.A.(fg yellow)
              (if is_debug then "(no new bindings in this debug session)"
               else "(no user bindings)")
          else
            List.iter (add_line Notty.A.empty) lines
        | ":set +t" ->
          show_type := true;
          add_line Notty.A.(fg green) "type display: on  (`:set -t` to disable)"
        | ":set -t" ->
          show_type := false;
          add_line Notty.A.(fg green) "type display: off"
        | ":clear" -> hist_lines := []
        | ":reset" when not is_debug ->
          let base_tc' = March_typecheck.Typecheck.base_env
            (March_errors.Errors.create ()) type_map in
          let tc_pre' = preregister_stdlib_types base_tc' stdlib_decls in
          let base_e' = March_eval.Eval.task_builtins @ March_eval.Eval.base_env in
          let (e', tc') = load_decls_into_env base_e' tc_pre' stdlib_decls in
          env := e'; tc_env := tc';
          session_decls := [];
          hist_lines := []
        | ":help" ->
          if is_debug then
            List.iter (add_line Notty.A.empty) [
              "Debug commands:";
              "  :continue :c        — resume execution";
              "  :back [n]           — step back n frames (default 1)";
              "  :forward [n]        — step forward n frames (default 1)";
              "  :step :s            — step forward 1 frame";
              "  :goto N             — jump to absolute frame N";
              "  :trace [n] :t [n]   — show last n trace frames (default 10)";
              "  :where :w           — show current position";
              "  :stack :sk          — show call stack";
              "  :diff [n]           — env diff vs n frames back (default 1)";
              "  :find <expr>        — find frame where expr is true";
              "  :replay :r          — replay from current frame with current env";
              "  :watch <expr>       — add watch expression";
              "  :unwatch <expr>     — remove watch expression";
              "  :watches            — list watch expressions";
              "  :actors             — list actors with message counts";
              "  :actor <pid> [n]    — show actor message history (jump to msg n)";
              "  :tsave <path>       — save trace to .mtr file";
              "  :tload <path>       — load trace from .mtr file";
              "  :env                — list bindings";
              "  :quit :q            — exit program";
              "";
              "Any other input is evaluated as a March expression.";
            ]
          else
          List.iter (add_line Notty.A.empty) [
            "Commands:";
            "  :quit :q            — exit";
            "  :env                — list bindings in scope";
            "  :type <expr>        — show inferred type without evaluating";
            "  :inspect <expr>     — show type and value  (alias: :i)";
            "  :doc <name>         — show documentation for a name";
            "  :load <file>        — load a .march source file";
            "  :reload             — reload the last :load-ed file";
            "  :clear              — clear transcript (keeps bindings)";
            "  :reset              — reset all bindings to stdlib baseline";
            "  :set +t             — show inferred type after each expression";
            "  :set -t             — hide inferred type (default)";
            "  :help               — this message";
            "";
            "Keys: Tab: complete | Up/Down: history";
            "      PgUp/PgDn or mouse wheel: scroll history";
            "      Ctrl+A/E: home/end | Ctrl+W: kill word | Ctrl+Y: yank";
            "Copy: Shift+drag to select, then Cmd+C (NOT Ctrl+C) to copy";
            "Magic: v = last result";
          ]
        | src when String.length src > 5 && String.sub src 0 5 = ":type" ->
          let expr_src = String.trim (String.sub src 5 (String.length src - 5)) in
          if expr_src = "" then
            add_line Notty.A.(fg red) "usage: :type <expr>"
          else begin
            let lexbuf = Lexing.from_string expr_src in
            (match (try Some (March_parser.Parse.repl_input_of_lexbuf lexbuf)
                    with _ -> None) with
            | Some (March_ast.Ast.ReplExpr e) ->
              let e' = March_desugar.Desugar.desugar_expr e in
              let input_ctx = March_errors.Errors.create () in
              let input_tc  = { !tc_env with errors = input_ctx } in
              let inferred  = March_typecheck.Typecheck.infer_repl_expr input_tc e' in
              let ty_str    = March_typecheck.Typecheck.pp_ty
                (March_typecheck.Typecheck.repr inferred) in
              if March_errors.Errors.has_errors input_ctx then
                add_line Notty.A.(fg red) "type error"
              else
                add_line Notty.A.(fg cyan) (Printf.sprintf "- : %s" ty_str)
            | _ -> add_line Notty.A.(fg red) "parse error")
          end
        | src when String.length src > 5 && String.sub src 0 5 = ":load" ->
          let path = String.trim (String.sub src 5 (String.length src - 5)) in
          if path = "" then
            add_line Notty.A.(fg red) "usage: :load <file>"
          else
            do_load_file path
        | ":reload" ->
          (match !loaded_file with
           | None ->
             add_line Notty.A.(fg yellow) "Nothing to reload."
           | Some path ->
             (match (try
               let ic = open_in path in
               let n  = in_channel_length ic in
               let b  = Bytes.create n in
               really_input ic b 0 n;
               close_in ic;
               Some (Bytes.to_string b)
             with Sys_error msg -> add_line Notty.A.(fg red)
               (Printf.sprintf "cannot open: %s" msg); None) with
             | None -> ()
             | Some file_src ->
               let lexbuf = Lexing.from_string file_src in
               Lexing.set_filename lexbuf path;
               (match (try
                 let m = March_parser.Parse.module_of_lexbuf lexbuf in
                 Some (let d = March_desugar.Desugar.desugar_module m in
              { d with March_ast.Ast.mod_decls = March_desugar.Lemma_erase.blank_lemmas d.March_ast.Ast.mod_decls })
               with _ -> add_line Notty.A.(fg red) "parse error in file"; None) with
               | None -> ()
               | Some desugared ->
                 let (errs, extra_decls, _) =
                   March_resolver.Resolver.resolve_imports ~on_warning:add_file_diag
                     ~source_file:path desugared in
                 report_stdlib_module_errors ~report:add_file_diag errs;
                 let (desugared, extra_decls) = link_loaded desugared extra_decls in
                 let file_mod =
                   March_ast.Ast.DMod (
                     desugared.March_ast.Ast.mod_name,
                     March_ast.Ast.Public,
                     desugared.March_ast.Ast.mod_decls,
                     March_ast.Ast.dummy_span)
                 in
                 (* The same loader as the first load: dependency order,
                    module impls registered. *)
                 tui_load_decls_list path (extra_decls @ [file_mod]);
                 add_line Notty.A.(fg green) (Printf.sprintf "reloaded %s" path))))
        | src when (let t = String.trim src in
                      (String.length t >= 8 && String.sub t 0 8 = ":inspect")
                      || (String.length t >= 2 && String.sub t 0 2 = ":i"
                          && (String.length t = 2 || t.[2] = ' '))) && not is_debug ->
          (* :inspect expr  /  :i expr — show type and value *)
          let prefix_len =
            let t = String.trim src in
            if String.length t >= 8 && String.sub t 0 8 = ":inspect" then 8
            else 2
          in
          let expr_src = String.trim (String.sub (String.trim src) prefix_len
            (String.length (String.trim src) - prefix_len)) in
          if expr_src = "" then
            add_line Notty.A.(fg red) "usage: :inspect <expr>"
          else begin
            let lexbuf = Lexing.from_string expr_src in
            (match (try Some (March_parser.Parse.repl_input_of_lexbuf lexbuf)
                    with _ -> None) with
            | Some (March_ast.Ast.ReplExpr e) ->
              let e' = March_desugar.Desugar.desugar_expr e in
              let input_ctx = March_errors.Errors.create () in
              let input_tc  = { !tc_env with errors = input_ctx } in
              let inferred  = March_typecheck.Typecheck.infer_repl_expr input_tc e' in
              let ty_str    = March_typecheck.Typecheck.pp_ty
                (March_typecheck.Typecheck.repr inferred) in
              if March_errors.Errors.has_errors input_ctx then
                add_line Notty.A.(fg red) "type error"
              else begin
                (try
                   let v   = March_eval.Eval.eval_expr !env e' in
                   let vs  = March_eval.Eval.value_to_string_pretty v in
                   add_line Notty.A.(fg cyan) (Printf.sprintf "type  : %s" ty_str);
                   add_line Notty.A.empty     (Printf.sprintf "value : %s" vs)
                 with
                 | March_eval.Eval.Eval_error msg ->
                   March_eval.Eval.clear_march_stack ();
                   add_line Notty.A.(fg red) (Printf.sprintf "runtime error: %s" msg)
                 | exn ->
                   March_eval.Eval.clear_march_stack ();
                   add_line Notty.A.(fg red) (Printf.sprintf "error: %s" (Printexc.to_string exn)))
              end
            | _ -> add_line Notty.A.(fg red) "parse error")
          end
        | src when String.length src > 4 && String.sub src 0 4 = ":doc" ->
          let name = String.trim (String.sub src 4 (String.length src - 4)) in
          if name = "" then
            add_line Notty.A.(fg red) "usage: :doc <name>"
          else begin
            match March_eval.Eval.lookup_doc name with
            | Some s -> add_line Notty.A.empty s
            | None   ->
              add_line Notty.A.(fg yellow)
                (Printf.sprintf "No documentation found for %s" name)
          end
        | src when String.length src > 5 && String.sub src 0 5 = ":save" ->
          let path = String.trim (String.sub src 5 (String.length src - 5)) in
          if path = "" then
            add_line Notty.A.(fg red) "usage: :save <file>"
          else
            add_line Notty.A.(fg yellow)
              (Printf.sprintf ":save %s — session tracking not yet implemented" path)
        | src when String.trim src = "" -> ()
        | src -> process_src src);
       (* Drain any values that were tap()ed during evaluation. *)
       List.iter (fun v ->
         let vs = March_eval.Eval.value_to_string_pretty v in
         add_line Notty.A.(fg (rgb_888 ~r:255 ~g:165 ~b:0))
           (Printf.sprintf "tap> %s" vs)
       ) (March_eval.Eval.tap_drain ());
       refresh_scope ();
       render_frame ()
     | Input.HistoryPrev ->
       (match History.prev hist with
        | None -> ()
        | Some entry ->
          let (buf, mbuf) = match List.rev (String.split_on_char '\n' entry) with
            | [] -> ("", [])
            | last :: rest -> (last, rest)
          in
          inp := { !inp with Input.buffer = buf;
                             Input.cursor = String.length buf;
                             Input.multiline_buf = mbuf };
          render_frame ())
     | Input.HistoryNext ->
       let entry = match History.next hist with None -> "" | Some e -> e in
       let (buf, mbuf) = match List.rev (String.split_on_char '\n' entry) with
         | [] -> ("", [])
         | last :: rest -> (last, rest)
       in
       inp := { !inp with Input.buffer = buf;
                          Input.cursor = String.length buf;
                          Input.multiline_buf = mbuf };
       render_frame ()
     | Input.Redraw | Input.Noop -> render_frame ()
     | Input.Complete ->
       let b = !inp.Input.buffer and c = !inp.Input.cursor in
       let i = ref c in
       while !i > 0 && b.[!i - 1] <> ' ' do decr i done;
       let prefix = String.sub b !i (c - !i) in
       let scope = List.map (fun (name, _v) -> (name, "")) !env in
       let items = Complete.complete prefix scope in
       (match items with
       | [] -> ()
       | [single] ->
         inp := Input.complete_replace !inp single;
         render_frame ()
       | multiple ->
         comp := CompOn { items = multiple; sel = 0 };
         render_frame ())
     | Input.HistorySearch -> () (* Phase 2 *)
    )
  in

  (* Preload a file before entering the loop (e.g. from forge interactive).
     After preloading, update the baseline so preloaded names are hidden
     from the scope panel — only user-typed bindings should appear. *)
  Option.iter do_preload_file preload_file;
  if preload_file <> None then scope_baseline := !env;

  (* Show :where immediately on entry so the user knows where they are. *)
  (match debug_hooks with
   | Some h -> nav_context h
   | None   -> ());
  refresh_scope ();
  render_frame ();

  while !running do
    (try match Tui.next_event tui with
     | `End -> running := false
     | `Resize _ -> render_frame ()
     | `Scroll `Up ->
       scroll_offset := !scroll_offset + 3;
       render_frame ()
     | `Scroll `Down ->
       scroll_offset := max 0 (!scroll_offset - 3);
       render_frame ()
     | `Key (`Page `Up, _) ->
       let (_, h) = Tui.size tui in
       scroll_offset := !scroll_offset + (h - 2);
       render_frame ()
     | `Key (`Page `Down, _) ->
       let (_, h) = Tui.size tui in
       scroll_offset := max 0 (!scroll_offset - (h - 2));
       render_frame ()
     | `Key key ->
       (match !comp with
        | CompOn { items; sel } ->
          let n = List.length items in
          (match key with
          | (`Tab, _) | (`Arrow `Down, _) ->
            comp := CompOn { items; sel = (sel + 1) mod n };
            render_frame ()
          | (`Arrow `Up, _) ->
            comp := CompOn { items; sel = (sel - 1 + n) mod n };
            render_frame ()
          | (`Enter, _) ->
            (* sel is always in [0, n) by the mod arithmetic in Tab/Up/Down *)
            let chosen = List.nth items sel in
            inp := Input.complete_replace !inp chosen;
            comp := CompOff;
            render_frame ()
          | (`Escape, _) ->
            comp := CompOff;
            render_frame ()
          | _ ->
            comp := CompOff;
            let (inp', action) = Input.handle_key !inp key in
            inp := inp';
            dispatch_action action)
        | CompOff ->
          let (inp', action) = Input.handle_key !inp key in
          inp := inp';
          dispatch_action action)
     with exn ->
       add_line Notty.A.(fg red)
         (Printf.sprintf "internal error: %s" (Printexc.to_string exn));
       render_frame ())
  done;
  History.save hist (history_path ());
  Tui.close tui

let run ?(stdlib_decls = []) ?(debug_hooks = None) ?(initial_env = None) ?(jit_ctx : March_jit.Repl_jit.t option = None) ?(preload_file = None) () =
  if Unix.isatty Unix.stdin && Unix.isatty Unix.stdout
  then run_tui ~stdlib_decls ~debug_hooks ~initial_env ~jit_ctx ~preload_file ()
  else run_simple ~stdlib_decls ~debug_hooks ~initial_env ~jit_ctx ~preload_file ()
