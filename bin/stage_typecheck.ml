(** The typecheck stage's dependency layer, driver side
    (specs/features/typecheck-layer.md).

    A project's dependencies do not change between edits of its own modules.
    [check] runs a typecheck that takes the dependency modules' part from a
    stored layer when there is one, and builds and stores the layer when
    there is not.  The typechecker's side ([Typecheck.check_module_core]'s
    [?layer]) decides what a layer holds and half of its key; this file has
    the other half of the key, the builder process, the switch and the verify
    mode.

    {b The switch.}  [MARCH_TYPECHECK_LAYERS=0] (or [off]) turns layers off:
    every check is whole-program.  [=eager] builds a missing layer at once
    instead of on the second build that asks for it.  [=verify] (eager too)
    runs the whole-program check as well, in a second process, and exits 3 if
    the two differ in any diagnostic, in the type of any expression, in any
    top-level scheme or in any function's own capabilities.
    [MARCH_TYPECHECK_LAYERS_DEBUG=1] prints one [[tclayer]] line per check to
    stderr saying what became of the layer.

    {b The builder is a child process.}  The layer is the state the check of
    the dependency modules ends in.  A build that finds no stored layer forks:
    the child runs that check and writes the layer, and the parent then reads
    the file, exactly as a later build does.  So a build that made the layer
    and one that found it run the same code on the same bytes, and a table the
    layer forgot shows up as a difference from the whole-program check in
    both, where the verify mode sees it, instead of only on a warm run.

    {b The second build makes the layer.}  A build that finds no layer for
    its key records the key ([Store.set_last_key]) and checks the whole
    program; the next build of the same command with the same key builds the
    layer.  A project whose dependencies change on every build (a path
    dependency being worked on) asks for a new key each time, and so never
    builds a layer it will not use. *)

module Tc = March_typecheck.Typecheck
module Layer = March_typecheck.Typecheck_layer
module Store = March_cas.Tc_layer_store
module Err = March_errors.Errors
module Ast = March_ast.Ast

type mode = Off | On | Eager | Verify

let mode () : mode =
  match Sys.getenv_opt "MARCH_TYPECHECK_LAYERS" with
  | Some ("0" | "off" | "false" | "no") -> Off
  | Some "eager" -> Eager
  | Some "verify" -> Verify
  | _ -> On

let debug () = Sys.getenv_opt "MARCH_TYPECHECK_LAYERS_DEBUG" <> None

(** What became of the layer in the last check: [""] when none was asked
    for, else "hit", "built" or "off: <why>". *)
let last_outcome : string ref = ref ""

let note (s : string) : unit =
  last_outcome := s;
  if debug () then Printf.eprintf "[tclayer] %s\n%!" s

(** The CAS tag of the switch: a build with layers off checks its modules in
    another order, which numbers type variables differently, and the post-TIR
    hash sees those numbers. *)
let cas_tag () : string list = if mode () = Off then [ "tclayers:off" ] else []

(* Variables under which the typechecker prints while it checks, or checks
   something else.  The builder's output is not replayed, so with one of them
   set the check is whole-program. *)
let bypass_env =
  [ "MARCH_DUMP_CAP_ROWS"; "MARCH_DUMP_DEP_PROVEN"; "MARCH_DEBUG_TC"; "MARCH_DEBUG_ORDER";
    "MARCH_TC_ORDER_TRACE"; "MARCH_CAPTURE_ESCAPE"; "MARCH_CAPTURE_FAULT";
    "MARCH_CAPTURE_DEBUG"; "MARCH_CAPTURE_ORACLE"; "MARCH_DEBUG_STDLIB_ERRORS" ]

let realpath_memo : (string, string) Hashtbl.t = Hashtbl.create 64

let realpath (p : string) : string =
  match Hashtbl.find_opt realpath_memo p with
  | Some r -> r
  | None ->
    let r = try Unix.realpath p with Unix.Unix_error _ -> p in
    Hashtbl.replace realpath_memo p r;
    r

(* [path] is [root] or inside it.  Both are real paths. *)
let under ~(root : string) (path : string) : bool =
  let n = String.length root in
  String.equal path root
  || (String.length path > n && String.sub path 0 n = root
      && (path.[n] = '/' || (n > 0 && root.[n - 1] = '/')))

(** The project's directory: the nearest directory at or above the entry
    file that holds a `forge.toml`, else the entry file's own directory. *)
let project_root (entry : string) : string =
  let start = Filename.dirname (realpath entry) in
  let rec up dir =
    if Sys.file_exists (Filename.concat dir "forge.toml") then Some dir
    else
      let parent = Filename.dirname dir in
      if String.equal parent dir then None else up parent in
  match up start with Some d -> d | None -> start

(** The directories on MARCH_LIB_PATH that hold dependencies: those outside
    the project's directory (and not around it). *)
let dependency_roots ~(entry_files : string list) : string list =
  match entry_files, Sys.getenv_opt "MARCH_LIB_PATH" with
  | [], _ | _, None | _, Some "" -> []
  | entry :: _, Some lib_path ->
    let proj = project_root entry in
    String.split_on_char ':' lib_path
    |> List.filter (fun p -> p <> "")
    |> List.map realpath
    |> List.filter (fun r -> not (under ~root:proj r) && not (under ~root:r proj))
    |> List.sort_uniq String.compare

(** Whether [file] belongs to a dependency of the project [entry] is in. *)
let in_dependency ~(entry : string) (file : string) : bool =
  file <> ""
  && (match dependency_roots ~entry_files:[ entry ] with
      | [] -> false
      | roots -> let f = realpath file in List.exists (fun root -> under ~root f) roots)

let key_field (b : Buffer.t) (name : string) (value : string) : unit =
  Buffer.add_string b name;
  Buffer.add_char b ' ';
  Buffer.add_string b (string_of_int (String.length value));
  Buffer.add_char b ':';
  Buffer.add_string b value;
  Buffer.add_char b '\n'

(* The command line without the output path: forge builds into a directory
   named after its own process id. *)
let argv_for_key () : string list =
  let rec go = function
    | "-o" :: _ :: rest -> "-o" :: go rest
    | a :: rest -> a :: go rest
    | [] -> [] in
  match Array.to_list Sys.argv with
  | _exe :: args -> go args
  | [] -> []

(* Every MARCH_* variable except this stage's own switches: a variable the
   typechecker reads is then in the key without a list to keep current. *)
let env_for_key () : string list =
  Unix.environment () |> Array.to_list
  |> List.filter (fun kv ->
      String.starts_with ~prefix:"MARCH_" kv
      && not (List.exists (fun own -> String.starts_with ~prefix:own kv)
                [ "MARCH_TYPECHECK_LAYERS="; "MARCH_TYPECHECK_LAYERS_DEBUG=";
                  "MARCH_TYPECHECK_LAYER_MAX_MB=";
                  "MARCH_TYPECHECK_MODULES="; "MARCH_TYPECHECK_MODULES_DEBUG=";
                  "MARCH_TYPECHECK_MODULES_MAX_MB=";
                  (* Where the proofs run, after this stage ([Proof_overlap]). *)
                  "MARCH_PROOF_OVERLAP=" ]))
  |> List.sort String.compare

(** The driver's half of the layer key, joined with the check's half
    ([Typecheck.layer_key]).  It fixes: the compiler; the stdlib seed the
    layer is checked on; the target family; the working directory, command
    line and MARCH_* environment (every flag and the library path's order);
    the dependency grants in force; and, for each dependency file, the path
    its spans carry and the real path behind it. *)
let full_key ~(stdlib_id : string) ~(for_js : bool) ~(dep_roots : string list)
    ~(layer_files : (string * string) list) ~(check_key : string) : string =
  let b = Buffer.create 4096 in
  key_field b "store" Store.version;
  key_field b "compiler" (Lazy.force March_cas.Cas.compiler_identity);
  key_field b "stdlib" stdlib_id;
  key_field b "js" (string_of_bool for_js);
  key_field b "cwd" (try Sys.getcwd () with Sys_error _ -> "");
  List.iter (key_field b "arg") (argv_for_key ());
  List.iter (key_field b "env") (env_for_key ());
  key_field b "grants" (Option.value ~default:"" (March_caps.Dep_grants.digest ()));
  List.iter (key_field b "root") dep_roots;
  List.iter (fun (f, real) -> key_field b "file" f; key_field b "real" real)
    (List.sort_uniq compare layer_files);
  key_field b "check" check_key;
  Digest.to_hex (Digest.string (Buffer.contents b))

(** One command in one directory: what [Store.last_key] is kept per. *)
let slot_id ~(for_js : bool) : string =
  let b = Buffer.create 1024 in
  key_field b "js" (string_of_bool for_js);
  key_field b "cwd" (try Sys.getcwd () with Sys_error _ -> "");
  List.iter (key_field b "arg") (argv_for_key ());
  List.iter (key_field b "env") (env_for_key ());
  Digest.to_hex (Digest.string (Buffer.contents b))

(* ── The project's own modules ───────────────────────────────────────────
   specs/features/typecheck-module-store.md.  On top of a layer, the result of
   each group of project modules is kept too ([Typecheck.check_decls_stored]).
   Opt-in: MARCH_TYPECHECK_MODULES=1 turns it on.  [=verify] also runs the same
   check without it, in a second process, and exits 3 if the two differ in
   anything: diagnostics and their order, the type of every expression down to
   its variables' numbers, every table and list a later stage can read.
   [MARCH_TYPECHECK_MODULES_DEBUG=1] prints a [[tcmodule]] line per group. *)

type modules_mode = Modules_off | Modules_on | Modules_verify

let modules_mode () : modules_mode =
  match Sys.getenv_opt "MARCH_TYPECHECK_MODULES" with
  | Some ("1" | "on" | "true" | "yes") -> Modules_on
  | Some "verify" -> Modules_verify
  | _ -> Modules_off

let modules_debug () = Sys.getenv_opt "MARCH_TYPECHECK_MODULES_DEBUG" <> None

(** Groups taken from the store and checked, in the last check. *)
let modules_reused = ref 0
let modules_checked = ref 0

(* [layer_key]: the full key of the layer in use, set before the store is asked
   for anything.  It names the compiler, the command line, the environment and
   the dependencies. *)
let module_store ~(layer_key : string ref) : Layer.module_store =
  let module S = March_cas.Tc_module_store in
  let full key = Digest.to_hex (Digest.string (S.version ^ "\n" ^ !layer_key ^ "\n" ^ key)) in
  { Layer.ms_find = (fun key -> S.find ~key:(full key));
    ms_put = (fun key contents -> S.store ~key:(full key) contents);
    ms_note = (fun s ->
        if String.starts_with ~prefix:"reused " s then incr modules_reused
        else if String.starts_with ~prefix:"checked " s then incr modules_checked;
        if modules_debug () then Printf.eprintf "[tcmodule] %s\n%!" s) }

let rec waitpid_retry pid =
  match Unix.waitpid [] pid with
  | r -> r
  | exception Unix.Unix_error (Unix.EINTR, _, _) -> waitpid_retry pid

(* Run [f] in a forked child whose stdout and stderr go to [out]; the child
   never returns.  [f]'s result is the child's exit status. *)
let in_child ~(out : string) (f : unit -> int) : int option =
  flush stdout;
  flush stderr;
  match Unix.fork () with
  | exception _ -> None   (* no fork on this platform, or none to be had *)
  | 0 ->
    (* An [exit] inside the typechecker must not run the driver's own
       [at_exit] work (temporary files, buffered output) a second time. *)
    at_exit (fun () -> Unix._exit 3);
    let code =
      try
        let fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600 in
        Unix.dup2 fd Unix.stdout;
        Unix.dup2 fd Unix.stderr;
        Unix.close fd;
        f ()
      with _ -> 2 in
    (try flush stdout with _ -> ());
    (try flush stderr with _ -> ());
    Unix._exit code
  | pid -> Some pid

let file_size path = try (Unix.stat path).Unix.st_size with Unix.Unix_error _ -> 0

(* Build the layer for [key] in a child and read it back. *)
let build_layer ~(key : string) ~(build : unit -> (string, string) result)
    : (string, string) result =
  let out = Filename.temp_file "march-tclayer" ".out" in
  let finish r = (try Sys.remove out with Sys_error _ -> ()); r in
  match
    in_child ~out (fun () ->
        (match build () with
         | Ok blob ->
           flush stdout;
           flush stderr;
           if file_size out > 0 then
             Store.refuse ~key "the check of the dependency modules printed output"
           else Store.store ~key blob
         | Error why -> Store.refuse ~key why);
        0)
  with
  | None -> finish (Error "the layer builder could not be started")
  | Some pid ->
    let (_, status) = waitpid_retry pid in
    finish
      (match Store.lookup ~key with
       | Store.Hit blob -> Ok blob
       | Store.Refused why -> Error why
       | Store.Miss ->
         let why = match status with
           | Unix.WEXITED n -> Printf.sprintf "the layer builder exited with status %d" n
           | Unix.WSIGNALED n -> Printf.sprintf "the layer builder was killed by signal %d" n
           | Unix.WSTOPPED _ -> "the layer builder stopped" in
         (* Not stored as a refusal when the store itself is unusable (no
            HOME): there is nowhere to put it. *)
         Store.refuse ~key why;
         Error why)

(** The hooks for a check of the program whose entry file (or, for `march
    check`, listed files) is [entry_files], or [None] when the check must be
    whole-program: layers are off, a variable is set under which the
    typechecker prints, or nothing on MARCH_LIB_PATH is a dependency. *)
let hooks ~(modules : bool) ~(entry_files : string list) ~(stdlib_id : string) ~(for_js : bool)
    : Layer.hooks option =
  last_outcome := "";
  modules_reused := 0;
  modules_checked := 0;
  if mode () = Off then None
  else
    match List.find_opt (fun v -> Sys.getenv_opt v <> None) bypass_env with
    | Some v -> note (Printf.sprintf "off: %s is set" v); None
    | None ->
      let dep_roots = dependency_roots ~entry_files in
      if dep_roots = [] || not (Store.usable ()) then None
      else begin
        let layer_files : (string, string) Hashtbl.t = Hashtbl.create 64 in
        let is_layer (d : Ast.decl) : bool =
          let f = Layer.decl_file d in
          f <> ""
          && (let real = realpath f in
              let dep = List.exists (fun root -> under ~root real) dep_roots in
              if dep then Hashtbl.replace layer_files f real;
              dep) in
        let layer_key = ref "" in
        let obtain ~key ~build =
          let key =
            full_key ~stdlib_id ~for_js ~dep_roots
              ~layer_files:(Hashtbl.fold (fun f r acc -> (f, r) :: acc) layer_files [])
              ~check_key:key in
          layer_key := key;
          match Store.lookup ~key with
          | Store.Hit blob -> note ("hit " ^ key); Ok blob
          | Store.Refused why -> Error why
          | Store.Miss ->
            let slot = slot_id ~for_js in
            let asked_before = Store.last_key ~slot = Some key in
            Store.set_last_key ~slot key;
            if asked_before || mode () <> On then
              (match build_layer ~key ~build with
               | Ok blob -> note ("built " ^ key); Ok blob
               | Error _ as e -> e)
            else
              Error "the first build with these dependencies; the next one makes the layer" in
        Some { Layer.lh_modules = (if modules then Some (module_store ~layer_key) else None);
               lh_is_layer = is_layer; lh_obtain = obtain; lh_note = note }
      end

(* ── Verify mode ─────────────────────────────────────────────────────── *)

type result = Err.ctx * (Ast.span, Tc.ty) Hashtbl.t * Tc.env

let span_text (sp : Ast.span) : string =
  Printf.sprintf "%s:%d:%d-%d:%d" sp.Ast.file sp.Ast.start_line sp.Ast.start_col
    sp.Ast.end_line sp.Ast.end_col

let one_line (s : string) : string =
  String.concat "\\n" (String.split_on_char '\n' s)

(** Everything a later stage or the user can see of a check, as sorted
    lines: each diagnostic with its labels and notes, the type of every
    expression, every top-level scheme, and each function's own
    capabilities.  Type variables are lettered afresh per line, so two checks
    that numbered them differently print the same. *)
let summary ?(with_types = true) ((errors, type_map, env) : result) : string list =
  let ty t = Tc.reset_tvar_display_names (); one_line (Tc.pp_ty (Tc.repr t)) in
  let diags =
    List.map (fun (d : Err.diagnostic) ->
        Printf.sprintf "D %s %s %s%s%s"
          (match d.Err.severity with Err.Error -> "error" | Err.Warning -> "warning" | Err.Hint -> "hint")
          (span_text d.Err.span) (one_line d.Err.message)
          (String.concat "" (List.map (fun (l : Err.label) ->
               " | label " ^ span_text l.Err.lbl_span ^ " " ^ one_line l.Err.lbl_message) d.Err.labels))
          (String.concat "" (List.map (fun n -> " | note " ^ one_line n) d.Err.notes)))
      (Err.sorted errors) in
  let types =
    if not with_types then []
    else Hashtbl.fold (fun sp t acc -> ("T " ^ span_text sp ^ " " ^ ty t) :: acc) type_map [] in
  let schemes =
    Tc.StrMap.fold (fun name sch acc ->
        (match sch with
         | Tc.Mono t -> Printf.sprintf "V %s %s" name (ty t)
         | Tc.Poly (ids, cs, t) ->
           Printf.sprintf "V %s forall %d (%d constraints). %s" name (List.length ids)
             (List.length cs) (ty t)) :: acc)
      env.Tc.vars [] in
  let caps =
    Hashtbl.fold (fun name cs acc ->
        Printf.sprintf "C %s %s" name (String.concat "," (List.sort String.compare cs)) :: acc)
      env.Tc.own_cap_closures [] in
  Tc.reset_tvar_display_names ();
  List.sort String.compare (diags @ types @ schemes @ caps)

let write_lines path (lines : string list) : unit =
  Out_channel.with_open_bin path (fun oc ->
      List.iter (fun l -> Out_channel.output_string oc l; Out_channel.output_char oc '\n') lines)

let read_lines path : string list =
  match In_channel.with_open_bin path In_channel.input_all with
  | s -> List.filter (fun l -> l <> "") (String.split_on_char '\n' s)
  | exception Sys_error _ -> []

(* The first [n] lines that are in one sorted list and not the other. *)
let differing ~(n : int) (a : string list) (b : string list) : string list =
  let rec go acc k a b =
    if k = 0 then List.rev acc
    else match a, b with
      | [], [] -> List.rev acc
      | x :: xs, [] -> go (("- " ^ x) :: acc) (k - 1) xs []
      | [], y :: ys -> go (("+ " ^ y) :: acc) (k - 1) [] ys
      | x :: xs, y :: ys ->
        let c = String.compare x y in
        if c = 0 then go acc k xs ys
        else if c < 0 then go (("- " ^ x) :: acc) (k - 1) xs b
        else go (("+ " ^ y) :: acc) (k - 1) a ys in
  go [] n a b

(** [summary] and more: every diagnostic in the order it was reported, and
    every table, list and environment entry with type variables by number. *)
let strict_summary ((errors, type_map, env) as r : result) : string list =
  let order =
    List.mapi (fun i (d : Err.diagnostic) ->
        Printf.sprintf "O %06d %s %s" i (span_text d.Err.span) (one_line d.Err.message))
      errors.Err.diagnostics in
  let types = [ Printf.sprintf "N types %d" (Hashtbl.length type_map) ] in
  (* [store_state_lines] has the types, with their variables by number. *)
  (summary ~with_types:false r @ order @ types @ List.map one_line (Tc.store_state_lines env))

(* A digest of [lines] that does not depend on their order: the exclusive or of
   their own digests, each salted with how often the line came before. *)
let lines_digest (lines : string list) : string =
  let sum = Bytes.make 16 '\000' in
  let seen : (string, int) Hashtbl.t = Hashtbl.create (1 lsl 16) in
  List.iter (fun l ->
      let d = Digest.string l in
      let n = Option.value ~default:0 (Hashtbl.find_opt seen d) in
      Hashtbl.replace seen d (n + 1);
      let d = if n = 0 then d else Digest.string (d ^ string_of_int n) in
      for i = 0 to 15 do
        Bytes.set sum i (Char.chr (Char.code (Bytes.get sum i) lxor Char.code d.[i]))
      done) lines;
  Digest.to_hex (Bytes.to_string sum)

(* Run [run] on a check that may reuse stored modules, and compare it with one
   that does not.  The full check runs in a child, which sends the digest of
   what it found and writes the lines out only when asked: there are about a
   million of them for a project the size of forgepm. *)
let verify_modules (layer : Layer.hooks) (run : layer:Layer.hooks option -> result) : result =
  let reference = Filename.temp_file "march-tcmodule-verify" ".full" in
  let out = Filename.temp_file "march-tcmodule-verify" ".out" in
  let (from_child, to_parent) = Unix.pipe ~cloexec:true () in
  let (from_parent, to_child) = Unix.pipe ~cloexec:true () in
  let child =
    in_child ~out (fun () ->
        Unix.close from_child;
        Unix.close to_child;
        let lines =
          strict_summary (run ~layer:(Some { layer with Layer.lh_modules = None; lh_note = ignore })) in
        let digest = lines_digest lines in
        ignore (Unix.write_substring to_parent digest 0 (String.length digest));
        (* The parent closes its end when it needs nothing more. *)
        if Unix.read from_parent (Bytes.create 1) 0 1 = 1 then
          write_lines reference ("ok" :: List.sort String.compare lines);
        0) in
  Unix.close to_parent;
  Unix.close from_parent;
  let fail fmt = Printf.ksprintf (fun s ->
      prerr_endline ("march: internal error: MARCH_TYPECHECK_MODULES=verify: " ^ s); exit 3) fmt in
  let r = run ~layer:(Some layer) in
  match child with
  | None -> fail "could not start the full check"
  | Some pid ->
    let reusing = strict_summary r in
    let full_digest =
      let b = Bytes.create 32 in
      let rec go at =
        if at = 32 then Bytes.to_string b
        else match Unix.read from_child b at (32 - at) with
          | 0 -> ""
          | n -> go (at + n)
          | exception Unix.Unix_error (Unix.EINTR, _, _) -> go at in
      go 0 in
    let same = full_digest = lines_digest reusing in
    if not same && full_digest <> "" then ignore (Unix.write_substring to_child "d" 0 1);
    Unix.close to_child;
    Unix.close from_child;
    ignore (waitpid_retry pid);
    (try Sys.remove out with Sys_error _ -> ());
    if same then begin
      (try Sys.remove reference with Sys_error _ -> ());
      if modules_debug () then
        Printf.eprintf "[tcmodule] verify: identical to a full check (%d lines; %d reused, %d checked)\n%!"
          (List.length reusing) !modules_reused !modules_checked;
      r
    end else
      match read_lines reference with
      | "ok" :: full ->
        let reusing = List.sort String.compare reusing in
        let mine = reference ^ ".reusing" in
        write_lines mine reusing;
        List.iter (fun l -> Printf.eprintf "  %s\n" l) (differing ~n:20 full reusing);
        fail "the check that reused %d modules differs from a full one.\n  full (-):    %s\n  \
              reusing (+): %s\nUnset MARCH_TYPECHECK_MODULES to build without it, and please report this."
          !modules_reused reference mine
      | _ -> fail "the full check did not finish"

(** Typecheck with [run], which is given the layer hooks when a layer may be
    used.  In verify mode the whole-program check runs too, in a child, and a
    difference is an internal error (exit 3). *)
let check ?(modules = false) ~(entry_files : string list) ~(stdlib_id : string) ~(for_js : bool)
    (run : layer:Layer.hooks option -> result) : result =
  let modules = modules && modules_mode () <> Modules_off in
  let layer = hooks ~modules ~entry_files ~stdlib_id ~for_js in
  let whole = run in
  let run ~layer = match layer with
    | Some l when modules && modules_mode () = Modules_verify -> verify_modules l whole
    | _ -> whole ~layer in
  Fun.protect ~finally:(fun () -> if !modules_checked > 0 then March_cas.Tc_module_store.trim ()) @@ fun () ->
  match mode (), layer with
  | Verify, Some _ ->
    let reference = Filename.temp_file "march-tclayer-verify" ".whole" in
    let out = Filename.temp_file "march-tclayer-verify" ".out" in
    let child =
      in_child ~out (fun () ->
          write_lines reference ("ok" :: summary (run ~layer:None));
          0) in
    let r = run ~layer in
    (match child with
     | None ->
       prerr_endline "march: internal error: MARCH_TYPECHECK_LAYERS=verify could not start the whole-program check";
       exit 3
     | Some pid ->
       ignore (waitpid_retry pid);
       (try Sys.remove out with Sys_error _ -> ());
       let layered = summary r in
       (match read_lines reference with
        | "ok" :: whole ->
          (match differing ~n:20 whole layered with
           | [] ->
             (try Sys.remove reference with Sys_error _ -> ());
             if debug () then
               Printf.eprintf "[tclayer] verify: identical to the whole-program check (%d lines; layer %s)\n%!"
                 (List.length layered) !last_outcome
           | diff ->
             let mine = reference ^ ".layered" in
             write_lines mine layered;
             Printf.eprintf
               "march: internal error: the typecheck with a dependency layer (%s) differs from the \
                whole-program typecheck.\n  whole-program (-): %s\n  layered (+):       %s\n"
               !last_outcome reference mine;
             List.iter (fun l -> Printf.eprintf "  %s\n" l) diff;
             Printf.eprintf "Set MARCH_TYPECHECK_LAYERS=0 to build without layers, and please report this.\n%!";
             exit 3)
        | _ ->
          prerr_endline "march: internal error: MARCH_TYPECHECK_LAYERS=verify: the whole-program check did not finish";
          exit 3));
    r
  | _ -> run ~layer
