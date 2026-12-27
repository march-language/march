(** What the driver says about a linked browser module (wasm32-unknown-unknown):
    the compile error for a function such a module cannot have, and the
    functions the page must supply.

    march_runtime_wasm.c defines what works without an operating system; the
    rest is in runtime/wasm-missing.list.  Using one of those is found by
    wasm-ld, after it has dropped every function nothing reaches, so a program
    is refused only for what its module would really run.  wasm-ld names a C
    symbol ("undefined symbol: march_file_read"); this module turns that into
    the March function the program called, where, and why it cannot work. *)

module Ast = March_ast.Ast
module Tir = March_tir.Tir
module B = March_tir.Llvm_builtins
module P = March_tir.Provenance
module E = March_errors.Errors

let has_prefix p s = String.starts_with ~prefix:p s

(** The symbols wasm-ld reported as undefined, and whether that is all it
    reported. *)
let undefined_symbols (stderr : string) : string list * bool =
  let marker = "undefined symbol: " in
  let syms = ref [] and only = ref true in
  String.split_on_char '\n' stderr |> List.iter (fun line ->
      match Str.search_forward (Str.regexp_string marker) line 0 with
      | i ->
        let j = i + String.length marker in
        syms := String.trim (String.sub line j (String.length line - j)) :: !syms
      | exception Not_found ->
        let mentions w =
          match Str.search_forward (Str.regexp_string w) line 0 with
          | _ -> true | exception Not_found -> false in
        (* clang's own last line ("linker command failed") says nothing new. *)
        if mentions "error:" && not (mentions "linker command failed") then only := false);
  List.sort_uniq String.compare !syms, !only

(** What a browser module lacks, and what to do instead, by symbol prefix:
    the first match counts. *)
let reasons : (string list * string * string) list = [
  [ "file_"; "dir_"; "csv_" ],
  "a browser module has no file system",
  "have the page's JavaScript fetch the data and pass it to the module as a String";
  [ "process_"; "io_read"; "signal_" ],
  "a browser module is not a process: it has no arguments, environment, standard input, \
   signals or child processes",
  "have the page's JavaScript pass the value in";
  [ "tcp_"; "tls_"; "udp_"; "quic_"; "dns_"; "http_"; "ws_" ],
  "a browser module cannot open a socket",
  "have the page's JavaScript make the request (`fetch`, `WebSocket`) and pass the reply in";
  [ "vault_" ],
  "a Vault is a table that actors share, and a browser module has no actors",
  "keep the value in the state you pass between calls";
  [ "try_call" ],
  "a panic ends a browser module, so nothing can catch it",
  "return a Result from the function that can fail";
  [ "gzip_"; "deflate_"; "zstd_"; "brotli_" ],
  "the compression libraries are native C libraries",
  "let the browser do it: it decompresses HTTP responses itself, and has `DecompressionStream`";
  [ "sys_"; "peak_rss"; "live_allocs"; "observe_"; "diag_"; "sched_stat" ],
  "a browser module cannot ask about the machine or the process it runs in",
  "have the page's JavaScript pass the value in";
  [ "gpu_" ],
  "this target has no GPU backend", "run it on the server";
  [ "test_"; "mock_" ],
  "the test runner does not run on this target", "run the tests natively or with `--target js`";
  [ "dispatch_"; "reload_"; "epoch_"; "remote_"; "dist_"; "clo_"; "frame_"; "register_"; "repl_" ],
  "a browser module cannot be hot-reloaded or join a cluster", "run it on the server";
  [ "actor_"; "task_"; "cancel_token_"; "chan_"; "mpst_"; "sched_"; "send"; "spawn"; "self";
    "sleep_"; "timer_"; "monitor"; "demonitor"; "mailbox_"; "is_alive"; "kill"; "pid_";
    "run_until_idle"; "own"; "get_cap"; "is_cap_valid"; "revoke_cap"; "get_actor_field";
    "delivery_"; "handle_" ],
  "a browser module runs on one thread and has no scheduler, so it has no actors, tasks, \
   channels or timers",
  "do the work in the call itself, or let the page's JavaScript schedule the calls";
]

let default_reason =
  "the browser runtime does not have it", "run it on the server"

let reason_of (symbol : string) : string * string =
  let n = if has_prefix "march_" symbol then String.sub symbol 6 (String.length symbol - 6)
    else symbol in
  match List.find_opt (fun (ps, _, _) -> List.exists (fun p -> has_prefix p n) ps) reasons with
  | Some (_, why, instead) -> why, instead
  | None -> default_reason

(** Every C function of the native runtime that compiled code can call. *)
let is_runtime_symbol : string -> bool =
  let tbl = lazy (
    let t = Hashtbl.create 1024 in
    List.iter (fun (b : B.builtin) ->
        Option.iter (fun c -> Hashtbl.replace t c ()) b.B.c_name) B.builtins;
    t) in
  fun s -> has_prefix "march_" s || Hashtbl.mem (Lazy.force tbl) s

(* ── The call path ──────────────────────────────────────────────────────── *)

(** Names a function's body mentions: calls, and functions used as values. *)
let mentions (fn : Tir.fn_def) : string list =
  let atom acc = function
    | Tir.AVar v -> v.Tir.v_name :: acc
    | Tir.ADefRef d -> d.Tir.did_name :: acc
    | Tir.ALit _ -> acc in
  March_tir.Policy_dce.fold_expr (fun acc e ->
      match e with
      | Tir.EApp (f, args) -> List.fold_left atom (f.Tir.v_name :: acc) args
      | Tir.EAtom a | Tir.EField (a, _) | Tir.ECase (a, _, _) -> atom acc a
      | Tir.ECallPtr (a, args) -> List.fold_left atom (atom acc a) args
      | Tir.ETuple args | Tir.EAlloc (_, args) | Tir.EStackAlloc (_, args)
      | Tir.EReuse (_, _, args) | Tir.EAllocHole (_, _, args, _) ->
        List.fold_left atom acc args
      | Tir.ERecord fs -> List.fold_left (fun acc (_, a) -> atom acc a) acc fs
      | Tir.EUpdate (a, fs) ->
        List.fold_left (fun acc (_, a) -> atom acc a) (atom acc a) fs
      | _ -> acc)
    [] fn.Tir.fn_body

(** The shortest path from an entry point to a use of [symbol], first caller
    first, without the use itself; and the builtin's March name. *)
let path_to ~(roots : string list) (fns : (string, Tir.fn_def) Hashtbl.t) (symbol : string)
  : (string list * string) option =
  let seen = Hashtbl.create 256 in
  let q = Queue.create () in
  let push parent n =
    if Hashtbl.mem fns n && not (Hashtbl.mem seen n) then begin
      Hashtbl.replace seen n (); Queue.add (n :: parent) q
    end in
  List.iter (push []) roots;
  let rec go () =
    match Queue.take_opt q with
    | None -> None
    | Some path ->
      let ms = List.rev (mentions (Hashtbl.find fns (List.hd path))) in
      (match List.find_opt (fun n ->
           not (Hashtbl.mem fns n) && B.c_symbol_of_march_name n = symbol) ms with
       | Some builtin -> Some (List.rev path, builtin)
       | None -> List.iter (push path) ms; go ()) in
  go ()

(** A function name as the program spells it: [File.read$String] is
    [File.read].  [None] for one the compiler made (a lifted lambda). *)
let source_name (n : string) : string option =
  let n = match String.index_opt n '$' with Some i -> String.sub n 0 i | None -> n in
  if n = "" || n.[String.length n - 1] = '.' then None
  else if String.ends_with ~suffix:"_spawn" n then
    Some (Printf.sprintf "spawn(%s)" (String.sub n 0 (String.length n - 6)))
  else Some n

(* ── Where the program calls it ─────────────────────────────────────────── *)

let rec dotted : Ast.expr -> string option = function
  | Ast.EVar n -> Some n.Ast.txt
  | Ast.ECon (n, [], _) -> Some n.Ast.txt
  | Ast.EField (e, n, _) -> Option.map (fun p -> p ^ "." ^ n.Ast.txt) (dotted e)
  | _ -> None

(** The first mention of [callee] inside the function whose source is at [at]. *)
let call_span (decls : Ast.decl list) ~(at : Ast.span) ~(callee : string) : Ast.span option =
  let last n = match String.rindex_opt n '.' with
    | Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n in
  let found = ref None in
  let holds (sp : Ast.span) =
    let within (l, c) =
      compare (l, c) (sp.Ast.start_line, sp.Ast.start_col) >= 0
      && compare (l, c) (sp.Ast.end_line, sp.Ast.end_col) <= 0 in
    sp.Ast.file = at.Ast.file && within (at.Ast.start_line, at.Ast.start_col) in
  let take e =
    let sp = March_typecheck.Typecheck_types.span_of_expr e in
    if sp.Ast.file = at.Ast.file then found := Some sp in
  let visit e =
    match e with
    | _ when !found <> None -> ()
    | Ast.ESend _ when callee = "send" -> take e
    | Ast.ESpawn (a, _) when Option.map (Printf.sprintf "spawn(%s)") (dotted a) = Some callee ->
      take e
    | Ast.EVar _ | Ast.EField _ ->
      (match dotted e with
       | Some n when n = callee || (n = last callee && not (String.contains n '.')) ->
         take e
       | _ -> ())
    | _ -> () in
  let rec decl = function
    | Ast.DFn (f, sp) when holds sp ->
      List.iter (fun (c : Ast.fn_clause) ->
          March_typecheck.Typecheck.iter_expr visit c.Ast.fc_body) f.Ast.fn_clauses
    | Ast.DLet (_, b, sp) when holds sp -> March_typecheck.Typecheck.iter_expr visit b.Ast.bind_expr
    | Ast.DMod (_, _, ds, _) -> List.iter decl ds
    | _ -> () in
  List.iter decl decls;
  !found

(** One diagnostic per function the program calls that needs [symbols], in
    source order, and the symbols that are not the runtime's: an [extern]'s
    own C function, which the caller reports as the linker did. *)
let diagnose ~(target : string) ~(entry : string) ~(is_user_file : string -> bool)
    ~(decls : Ast.decl list) (m : Tir.tir_module) (symbols : string list)
  : E.diagnostic list * string list =
  let runtime, other = List.partition is_runtime_symbol symbols in
  let fns = Hashtbl.create 1024 in
  List.iter (fun (f : Tir.fn_def) -> Hashtbl.replace fns f.Tir.fn_name f) m.Tir.tm_fns;
  let user n = match P.effective_span n with
    | Some sp -> is_user_file sp.Ast.file | None -> false in
  let user_fns = List.filter_map (fun (f : Tir.fn_def) ->
      if user f.Tir.fn_name then Some f.Tir.fn_name else None) m.Tir.tm_fns in
  let exported = List.filter (fun n -> List.mem n m.Tir.tm_exports || n = "main") user_fns in
  let seen = Hashtbl.create 8 in
  let diags = List.filter_map (fun symbol ->
      let path = match path_to ~roots:exported fns symbol with
        | Some p -> Some p | None -> path_to ~roots:user_fns fns symbol in
      let why, instead = reason_of symbol in
      let hops, builtin = match path with
        | Some (p, b) -> p, b
        | None ->
          [], (match List.find_opt (fun (b : B.builtin) -> b.B.c_name = Some symbol) B.builtins with
              | Some b -> b.B.march_name | None -> symbol) in
      (* The program's own part of the path, then the first name past it. *)
      let rec split mine = function
        | n :: rest when user n -> split (n :: mine) rest
        | rest -> mine, rest in
      let mine, beyond = split [] hops in
      let names = List.filter_map source_name in
      let callee = match names beyond with n :: _ -> n | [] -> builtin in
      if Hashtbl.mem seen callee then None
      else begin
        Hashtbl.replace seen callee ();
        let at = match List.find_map P.effective_span mine with
          | Some sp -> sp
          | None -> { Ast.dummy_span with Ast.file = entry } in
        let call = call_span decls ~at ~callee in
        let span = Option.value call ~default:at in
        let rec uniq = function
          | a :: (b :: _ as rest) when a = b -> uniq rest
          | a :: rest -> a :: uniq rest | [] -> [] in
        let route = uniq (names (List.rev mine) @ [ callee ]) in
        let notes =
          (if List.length route > 2 then
             [ "reached through " ^ String.concat " -> " (List.map (fun n -> "`" ^ n ^ "`") route) ]
           else [])
          @ [ "instead, " ^ instead ] in
        Some (call <> None, why, E.make ~notes ~code:March_errors.Code.wasm_unsupported ~span
                (Printf.sprintf "`%s` does not work on `%s`: %s." callee target why))
      end) runtime in
  (* One `spawn` needs several runtime functions, some that no March code
     names: a finding with no call to point at only counts when nothing else
     was reported for the same reason. *)
  let placed, rest = List.partition (fun (at_call, _, _) -> at_call) diags in
  let rest = List.filteri (fun i (_, why, _) ->
      not (List.exists (fun (_, w, _) -> w = why) placed)
      && not (List.exists (fun (_, w, _) -> w = why) (List.filteri (fun j _ -> j < i) rest))) rest in
  let diags = List.map (fun (_, _, d) -> d) (placed @ rest) in
  List.stable_sort (fun (a : E.diagnostic) (b : E.diagnostic) ->
      compare (a.E.span.Ast.start_line, a.E.span.Ast.start_col)
        (b.E.span.Ast.start_line, b.E.span.Ast.start_col)) diags, other

(* ── What the page must supply ──────────────────────────────────────────── *)

(** The runtime's own imports in a module, as [("march", "now_ms")]: the clock,
    random bytes, and the `Math` functions.  Read from the import section
    (id 2). *)
let runtime_imports (path : string) : (string * string) list =
  let s = In_channel.with_open_bin path In_channel.input_all in
  let pos = ref 8 in
  let byte () = let b = Char.code s.[!pos] in incr pos; b in
  let uleb () =
    let rec go shift acc =
      let b = byte () in
      let acc = acc lor ((b land 0x7f) lsl shift) in
      if b land 0x80 = 0 then acc else go (shift + 7) acc in
    go 0 0 in
  let name () = let n = uleb () in let r = String.sub s !pos n in pos := !pos + n; r in
  let imports () =
    List.init (uleb ()) Fun.id |> List.map (fun _ ->
        let m = name () in
        let f = name () in
        (match byte () with
         | 0 -> ignore (uleb ())                                (* func: type *)
         | 1 -> ignore (byte ());                               (* table *)
           let fl = uleb () in ignore (uleb ()); if fl land 1 = 1 then ignore (uleb ())
         | 2 -> let fl = uleb () in ignore (uleb ());           (* memory *)
           if fl land 1 = 1 then ignore (uleb ())
         | 3 -> pos := !pos + 2                                 (* global *)
         | _ -> ignore (byte ()); ignore (uleb ()));            (* tag *)
        m, f) in
  let rec section () =
    if !pos >= String.length s then []
    else
      let id = byte () in
      let size = uleb () in
      if id = 2 then imports () else (pos := !pos + size; section ()) in
  match section () with
  | l -> List.filter (fun (m, _) -> m = "march" || m = "math") l |> List.sort_uniq compare
  | exception Invalid_argument _ -> []

(** The line the driver prints when there are any. *)
let import_note (imports : (string * string) list) : string option =
  let of_module m = List.filter_map (fun (m', f) -> if m = m' then Some f else None) imports in
  let part m what = match of_module m with
    | [] -> []
    | fs -> [ Printf.sprintf "\"%s\": %s (%s)" m (String.concat ", " fs) what ] in
  match part "march" "clock and random bytes" @ part "math" "the functions of JavaScript's `Math`" with
  | [] -> None
  | parts ->
    Some ("note: the page must supply these imports to instantiate the module: "
          ^ String.concat "; " parts ^ "\n")
