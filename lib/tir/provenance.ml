(** Source provenance side table: [fn_name -> origin].

    TIR's [fn_def] carries no span (lib/tir/tir.ml), and adding one would
    churn every TIR snapshot and [Serialize]; this table is the side-table
    alternative (specs/plans/incremental-codegen-cas-plan.md §7, A2), the same
    shape as [Js_emit]'s [fn_lines].

    Lifecycle (one table per lowering, module-level like [Mono.repr_table]):
    - [reset] at the start of [Lower.lower_module]; the REPL/JIT lowers one
      fragment per call, so its table is per-fragment with no opt-out needed.
    - lowering [note_span]s every parsed fn (top-level, lambda) under the
      name it has at creation, and [rename]s it at each later rename site;
    - a local NAMED fn (`fn go(...)` inside a body) keeps its source name, so
      that name is not a key: lowering [note_local]s it into the list of the
      top-level fn being lowered ([attach_locals]), and Defun asks
      [local_span] for the k-th `go` of the host it is lifting from;
    - [seed_from_lowering] at the END of [Lower.lower_module] turns the noted
      spans into origins for the final [tm_fns];
    - passes that create functions [record] a derivation; [sweep] after each
      pass names the pass for anything that slipped through, so every emitted
      function has an origin even when a pass forgets to record.

    Consumers: [Llvm_toplevel] (function-level [!dbg] under [--debug-info] and
    the [!march.provenance] named metadata), and [--dump-provenance]. *)

type derivation =
  | Mono_of of string * Tir.ty list      (* generic fn, type args *)
  | Fusion_of of string * string         (* producer, consumer *)
  | Hof_spec_of of string * string       (* g, specialised argument symbol *)
  | Defun_of of string                   (* the lambda's lowering-time name *)
  | Join_point_of of string
  | Inlined_from of string
  | Clone_of of string * string          (* original, reason (dps, unboxed, …) *)

type origin = {
  src_span : March_ast.Ast.span option;
  host     : string option;
  derived  : derivation list;
  passes   : string list;
}

let table : (string, origin) Hashtbl.t = Hashtbl.create 1024

(* Spans noted during lowering, by the name the fn carries at that moment.
   Kept after seeding: nested fns (lambdas, local [fn]s) never reach [tm_fns]
   but Defun's apply fn inherits their span from here. *)
let pending : (string, March_ast.Ast.span) Hashtbl.t = Hashtbl.create 1024

(* Local named fns.  A local `fn go` is called [go] in the TIR until Defun
   lifts it, and a program has many: `pending` keyed by that name gave every
   [go] the span of whichever was lowered LAST (prelude `length`'s helper
   reported at a line of stdlib/shell_render.march).  So they are kept per
   top-level fn instead, in lowering order: [staged] collects them while one
   fn's body lowers, [locals] holds the finished lists under the fn's name
   ([rename] moves a list with its fn, [record ~from] hands a clone its
   original's).  specs/progress/2026-11-26-local-fn-provenance.md *)
type locals = (string * March_ast.Ast.span) list

let staged : locals ref = ref []
let locals : (string, locals) Hashtbl.t = Hashtbl.create 256

(* A fn is noted under its bare creation-time name and, when it belongs to a
   module, [rename]d to the qualified one right after.  Until then it sits on
   the key of any earlier fn that KEEPS that bare name (a prelude fn, an
   entry-module fn): prelude `reverse` lost its span and its local fns to
   whichever `Mod.reverse` was lowered after it.  So a note that lands on an
   occupied key sets the occupant aside, and the rename that moves the
   newcomer away puts it back. *)
let displaced_spans : (string, March_ast.Ast.span) Hashtbl.t = Hashtbl.create 16
let displaced_locals : (string, locals) Hashtbl.t = Hashtbl.create 16

let module_file : string option ref = ref None
let current_host : string option ref = ref None

(* Where compiler-made glue came from (package B4 of
   specs/plans/2026-12-21-compiler-speed-parallel-plan.md).  Drop glue and the
   functions actor lowering writes have no span and no host in [table], and
   giving them one would change what a crash report and the function table
   print for them.  So their origin lives here, read only by [origin_files]
   (the unit partition), never by [effective_span]. *)
type glue =
  | Glue_span of March_ast.Ast.span   (* actor lowering: the actor declaration *)
  | Glue_of_fn of string              (* a closure's drop: its apply function *)
  | Glue_of_types of Tir.ty list      (* a type's drop: the types it releases *)

let glue : (string, glue) Hashtbl.t = Hashtbl.create 1024

(* Declared types, by TIR name and by bare name (a [TCon] may carry either).
   Two declarations can share a bare name, so every span is kept. *)
let type_spans : (string, March_ast.Ast.span) Hashtbl.t = Hashtbl.create 256

let note_glue name (g : glue) =
  if not (Hashtbl.mem glue name) then Hashtbl.replace glue name g

let note_type name (sp : March_ast.Ast.span) =
  (* A declaration with no location (a type the desugarer wrote for a
     protocol or a topology) belongs to no file: the program's. *)
  let sp =
    if sp.March_ast.Ast.start_line > 0 then sp
    else { March_ast.Ast.dummy_span with March_ast.Ast.file = "" } in
  let add k =
    if not (List.mem sp (Hashtbl.find_all type_spans k)) then Hashtbl.add type_spans k sp in
  add name;
  (match String.rindex_opt name '.' with
   | Some i -> add (String.sub name (i + 1) (String.length name - i - 1))
   | None -> ())

let reset () =
  Hashtbl.reset glue;
  Hashtbl.reset type_spans;
  Hashtbl.reset table;
  Hashtbl.reset pending;
  Hashtbl.reset locals;
  Hashtbl.reset displaced_spans;
  Hashtbl.reset displaced_locals;
  staged := [];
  module_file := None;
  current_host := None

let note_local name (sp : March_ast.Ast.span) =
  if sp.March_ast.Ast.start_line > 0 then staged := (name, sp) :: !staged

let enter_locals () : locals =
  let saved = !staged in
  staged := [];
  saved

let leave_locals (saved : locals) : locals =
  let got = List.rev !staged in
  staged := saved;
  got

let attach_locals name (ls : locals) =
  (match Hashtbl.find_opt locals name with
   | Some prev -> Hashtbl.add displaced_locals name prev; Hashtbl.remove locals name
   | None -> ());
  if ls <> [] then Hashtbl.replace locals name ls

(* The source name of a local fn as Defun meets it.
   [Lower_decls.uniquify_fn] renames one that shadows to [go$sh<n>], and TRMC
   puts a [go$dps] helper beside a modulo-cons [go]: the same declaration.
   [Mono.split_local_instances] copies a local generic fn called at several
   types as [go$mi<n>]: the same declaration too. *)
let dps_suffix = "$dps"

let is_dps_local (name : string) : bool =
  let n = String.length name and k = String.length dps_suffix in
  n > k && String.sub name (n - k) k = dps_suffix

let source_name_of_local (name : string) : string =
  let name =
    if is_dps_local name
    then String.sub name 0 (String.length name - String.length dps_suffix) else name in
  let n = String.length name in
  let rec digits i = if i > 0 && name.[i - 1] >= '0' && name.[i - 1] <= '9' then digits (i - 1) else i in
  let d = digits n in
  if d < n && d >= 3 && (String.sub name (d - 3) 3 = "$sh" || String.sub name (d - 3) 3 = "$mi")
  then String.sub name 0 (d - 3)
  else name

let local_span ~host name (k : int) : March_ast.Ast.span option =
  match Hashtbl.find_opt locals host with
  | None -> None
  | Some ls ->
    let src = source_name_of_local name in
    (match List.filter (fun (n, _) -> n = src) ls with
     | [] -> None
     | same ->
       (* The k-th local of that name in the host, by lowering order.  Past
          the end (a pass duplicated a body) the first is the best answer. *)
       Some (snd (match List.nth_opt same k with Some e -> e | None -> List.hd same)))

let note_span name (sp : March_ast.Ast.span) =
  (* [Ast.dummy_span] (derived/synthesised decls) has line 0: skip it so
     [span_of] falls through to the host's span.  An EMPTY file name is not
     a reason to skip: a module parsed from a string (tests, the REPL) has
     real lines and no file. *)
  (match Hashtbl.find_opt pending name with
   | Some prev -> Hashtbl.add displaced_spans name prev; Hashtbl.remove pending name
   | None -> ());
  if sp.March_ast.Ast.start_line > 0 then Hashtbl.replace pending name sp

(* Undo one displacement of [name] in [tbl], if there is one. *)
let restore_displaced displaced tbl name =
  match Hashtbl.find_opt displaced name with
  | Some prev -> Hashtbl.remove displaced name; Hashtbl.replace tbl name prev
  | None -> ()

let rename ~old ~new_ =
  if old <> new_ then begin
    (match Hashtbl.find_opt pending old with
     | Some sp -> Hashtbl.remove pending old; Hashtbl.replace pending new_ sp
     | None -> ());
    restore_displaced displaced_spans pending old;
    (match Hashtbl.find_opt table old with
     | Some o -> Hashtbl.remove table old; Hashtbl.replace table new_ o
     | None -> ());
    (match Hashtbl.find_opt locals old with
     | Some ls -> Hashtbl.remove locals old; Hashtbl.replace locals new_ ls
     | None -> ());
    restore_displaced displaced_locals locals old
  end

(* [find], [span_of] and [effective_span] are TRACED inputs of emission
   ([Emit_trace]): the emitter reads source positions through them (panic
   sites, the function table), and they change with every edit that moves a
   line.  [find_raw] and friends are the lookups themselves. *)
let find_raw name = Hashtbl.find_opt table name

let find name =
  let r = find_raw name in
  Emit_trace.note "provenance.find" name r;
  r

let span_of_raw name =
  match Hashtbl.find_opt table name with
  | Some { src_span = Some sp; _ } -> Some sp
  | _ -> Hashtbl.find_opt pending name

let span_of name =
  let r = span_of_raw name in
  Emit_trace.note "provenance.span_of" name r;
  r

let seed_from_lowering ~file (m : Tir.tir_module) =
  if file <> "" then module_file := Some file;
  List.iter (fun (fn : Tir.fn_def) ->
      let name = fn.Tir.fn_name in
      if not (Hashtbl.mem table name) then
        Hashtbl.replace table name
          { src_span = Hashtbl.find_opt pending name; host = None;
            derived = []; passes = ["lower"] })
    m.Tir.tm_fns

let record name ?host ?from ?span ?derived ~pass () =
  let inherited = Option.bind from (fun n -> Hashtbl.find_opt table n) in
  (* A clone of a top-level fn has the same local fns as its original. *)
  (match Option.bind from (Hashtbl.find_opt locals) with
   | Some ls when not (Hashtbl.mem locals name) -> Hashtbl.replace locals name ls
   | _ -> ());
  let host = match host with
    | Some h -> Some h
    | None ->
      (match !current_host with
       | Some h -> Some h
       | None -> Option.bind inherited (fun o -> o.host)) in
  let src_span = match span with
    | Some given -> given
    | None ->
      (match Option.bind from span_of with
       | Some sp -> Some sp
       | None -> Hashtbl.find_opt pending name) in
  let derived = (match derived with Some d -> [d] | None -> [])
                @ (match inherited with Some o -> o.derived | None -> []) in
  let passes = match inherited with
    | Some o -> pass :: o.passes | None -> [pass] in
  Hashtbl.replace table name { src_span; host; derived; passes }

let with_host host f =
  let saved = !current_host in
  current_host := Some host;
  Fun.protect ~finally:(fun () -> current_host := saved) f

let sweep ~pass (m : Tir.tir_module) =
  List.iter (fun (fn : Tir.fn_def) ->
      if not (Hashtbl.mem table fn.Tir.fn_name) then
        Hashtbl.replace table fn.Tir.fn_name
          { src_span = Hashtbl.find_opt pending fn.Tir.fn_name; host = None;
            derived = []; passes = [pass] })
    m.Tir.tm_fns

(** The span to emit for [name]: its own, else its host's (transitively),
    else [None] (the emitter falls back to the module file, line 1). *)
let effective_span_raw name =
  let rec go seen name =
    if List.mem name seen then None else
    match span_of_raw name with
    | Some sp -> Some sp
    | None ->
      (match Hashtbl.find_opt table name with
       | Some { host = Some h; _ } -> go (name :: seen) h
       | _ -> None)
  in
  go [] name

let effective_span name =
  let r = effective_span_raw name in
  Emit_trace.note "provenance.effective_span" name r;
  r

(** The entry file, as emission reads it: a TRACED read, like the positions
    above.  It is an absolute path when the compiler was given one, so
    hashing it into every unit's key ([March_cas.Unit_key]) would tie every
    unit to one directory; only debug information reads it. *)
let entry_file () : string option =
  let r = !module_file in
  Emit_trace.note "provenance.module_file" "" r;
  r

let () =
  Emit_trace.register "provenance.module_file" (fun _ -> Emit_trace.digest !module_file);
  Emit_trace.register "provenance.find" (fun n -> Emit_trace.digest (find_raw n));
  Emit_trace.register "provenance.span_of" (fun n -> Emit_trace.digest (span_of_raw n));
  Emit_trace.register "provenance.effective_span"
    (fun n -> Emit_trace.digest (effective_span_raw n))

(* ── Origins: every source file a function's code depends on ─────────── *)

(** The origin of code that belongs to no source file: the program as a
    whole.  Glue nobody recorded, and code that exists only because some
    caller asked for it (an owned clone), carry it. *)
let program_origin = ""

(* The declaring files of every named type in [tys].  A type with no
   declaration on record (a builtin, a closure struct, an anonymous record)
   adds nothing. *)
let type_origin_files (tys : Tir.ty list) : string list =
  let acc = ref [] in
  let rec go (t : Tir.ty) =
    match t with
    | Tir.TInt | Tir.TFloat | Tir.TBool | Tir.TString | Tir.TUnit | Tir.TVar _ -> ()
    | Tir.TTuple ts -> List.iter go ts
    | Tir.TRecord fs -> List.iter (fun (_, t) -> go t) fs
    | Tir.TFn (ps, r) -> List.iter go ps; go r
    | Tir.TPtr t -> go t
    | Tir.TCon (n, args) ->
      let spans = match Hashtbl.find_all type_spans n with
        | [] ->
          (match String.rindex_opt n '.' with
           | Some i ->
             Hashtbl.find_all type_spans (String.sub n (i + 1) (String.length n - i - 1))
           | None -> [])
        | l -> l in
      List.iter (fun (sp : March_ast.Ast.span) -> acc := sp.March_ast.Ast.file :: !acc) spans;
      List.iter go args in
  List.iter go tys;
  List.sort_uniq String.compare !acc

(** A function from a TIR function name to its origins: the sorted set of
    source files its code depends on, [program_origin] among them when part
    of it belongs to no file.  The rule (the classifier of
    specs/plans/backend-object-cache-prototype/split_ll.py, on the tables
    instead of their dump):

    - its own span's file; without a span, its host's origins; without a
      host, those of the function its first derivation names; without any
      of them, [program_origin];
    - plus its host's origins;
    - plus, per derivation: the declaring files of the types a
      monomorphisation instantiated it at; the origins of the functions a
      fusion or a higher-order specialisation combined; [program_origin]
      for an owned clone (it exists when some call site hands an argument
      over, which the callee's own source does not decide);
    - glue: an actor function has its actor declaration's file, a closure's
      drop the origins of its apply function, a type's drop the declaring
      files of the types it names (none, for builtin types only).

    The result depends on the function's own derivation and on nothing
    else: not on how many functions the program has, nor on their order.
    The returned function memoises, so make one per use of the tables. *)
let origin_resolver () : string -> string list =
  let memo : (string, string list) Hashtbl.t = Hashtbl.create 4096 in
  let union a b = List.sort_uniq String.compare (List.rev_append a b) in
  (* Chains can loop (a host that names its own clone).  A walk that met a
     function already on its path dropped that edge, so only the answer of
     the walk's root is complete then; nothing below it is remembered. *)
  let cuts = ref 0 in
  let rec go seen name =
    match Hashtbl.find_opt memo name with
    | Some r -> r
    | None ->
      if List.mem name seen then (incr cuts; []) else begin
        let cuts_before = !cuts in
        let is_root = seen = [] in
        let seen = name :: seen in
        let known n = Hashtbl.mem table n || Hashtbl.mem glue n || Hashtbl.mem pending n in
        let r =
          match Hashtbl.find_opt glue name with
          | Some (Glue_span sp) -> [ sp.March_ast.Ast.file ]
          | Some (Glue_of_fn f) -> if known f then go seen f else [ program_origin ]
          | Some (Glue_of_types tys) -> type_origin_files tys
          | None ->
            (match Hashtbl.find_opt table name with
             | None ->
               (match Hashtbl.find_opt pending name with
                | Some sp -> [ sp.March_ast.Ast.file ]
                | None -> [ program_origin ])
             | Some o ->
               let source_of = function
                 | Mono_of (f, _) | Fusion_of (f, _) | Hof_spec_of (f, _) | Defun_of f
                 | Join_point_of f | Inlined_from f | Clone_of (f, _) -> f in
               let base =
                 match (match o.src_span with Some sp -> Some sp
                                            | None -> Hashtbl.find_opt pending name) with
                 | Some sp -> [ sp.March_ast.Ast.file ]
                 | None ->
                   (match o.host, o.derived with
                    | Some _, _ -> []
                    | None, d :: _ when source_of d <> name && known (source_of d) ->
                      go seen (source_of d)
                    | None, _ -> [ program_origin ]) in
               let from_host = match o.host with Some h -> go seen h | None -> [] in
               let from_derived = List.concat_map (function
                   | Mono_of (_, tys) -> type_origin_files tys
                   | Clone_of (_, "owned") -> [ program_origin ]
                   | Fusion_of (a, b) | Hof_spec_of (a, b) ->
                     List.concat_map (fun f -> if known f then go seen f else []) [ a; b ]
                   | Defun_of _ | Join_point_of _ | Inlined_from _ | Clone_of _ -> [])
                   o.derived in
               union base (union from_host from_derived)) in
        if is_root || !cuts = cuts_before then Hashtbl.replace memo name r;
        r
      end in
  go []

(** How a crash report names a source file: a stdlib file (one whose
    directory is literally named "stdlib", the rule bin/main.ml's backtrace
    uses) as "stdlib/<name>.march", so where the compiler is installed does
    not end up in the program; any other file as the compiler was given it. *)
let display_file (file : string) : string =
  if Filename.basename (Filename.dirname file) = "stdlib"
  then "stdlib/" ^ Filename.basename file
  else file

let string_of_span (sp : March_ast.Ast.span) =
  Printf.sprintf "%s:%d:%d" sp.March_ast.Ast.file sp.March_ast.Ast.start_line
    sp.March_ast.Ast.start_col

let string_of_derivation = function
  | Mono_of (g, tys) ->
    Printf.sprintf "mono(%s[%s])" g (String.concat "," (List.map Pp.string_of_ty tys))
  | Fusion_of (p, c) -> Printf.sprintf "fusion(%s,%s)" p c
  | Hof_spec_of (g, a) -> Printf.sprintf "hof_spec(%s,%s)" g a
  | Defun_of l -> Printf.sprintf "defun(%s)" l
  | Join_point_of f -> Printf.sprintf "join_point(%s)" f
  | Inlined_from f -> Printf.sprintf "inlined_from(%s)" f
  | Clone_of (f, why) -> Printf.sprintf "clone(%s,%s)" f why

(** One-line rendering used by [!march.provenance] and [--dump-provenance]:
    [span<TAB>host<TAB>derivations<TAB>passes]. *)
let render_fields (o : origin) =
  [ (match o.src_span with Some sp -> string_of_span sp | None -> "-");
    (match o.host with Some h -> h | None -> "-");
    (match o.derived with [] -> "-"
      | ds -> String.concat ";" (List.map string_of_derivation ds));
    String.concat ";" (List.rev o.passes) ]

let render (o : origin) = String.concat "\t" (render_fields o)

(** The same fields, space-separated, for an LLVM metadata string. *)
let render_meta (o : origin) =
  String.concat " " (List.map2 (fun k v -> k ^ "=" ^ v)
                       ["span"; "host"; "derived"; "passes"] (render_fields o))

let all () =
  Hashtbl.fold (fun k v acc -> (k, v) :: acc) table []
  |> List.sort (fun (a, _) (b, _) -> compare a b)

let dump oc =
  List.iter (fun (name, o) ->
      output_string oc name; output_char oc '\t';
      output_string oc (render o); output_char oc '\n') (all ())
