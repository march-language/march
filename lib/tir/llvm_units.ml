(** A program emitted as more than one LLVM module (MARCH_UNITS; package B3 of
    specs/plans/2026-12-21-compiler-speed-parallel-plan.md).

    {!emit} partitions the program's functions, emits each part with
    {!Llvm_unit.emit_unit}, and returns one IR text per part.  The first text
    is the program's SHARED unit: {!Llvm_shared.emit_shared}'s output (entry
    point, hot-reload slot tables, the atom table, capability markers, test
    table) around the first part's functions.  Every other text is one part's
    functions and what only they need.  The texts are compiled separately and
    linked.

    What crosses a unit boundary:
    - A top-level function is defined in one unit with the linkage it always
      had (external); a unit that mentions it gets a [declare] with the
      definition's own signature ({!fn_declare}).
    - `$clo_wrap`, `__march_eq_*` and `__march_ifdispatch$*` are
      [linkonce_odr] in every unit that asks for one ([Llvm_ctx.multi_unit]).
    - [@march_atom_to_string] is defined once, in the shared unit, from every
      unit's atoms, with hidden visibility instead of internal linkage.
    - Each unit other than the first has an init function,
      [@march_unit_init.<k>], that registers its own function table
      (runtime: one [march_fn_unit] per registration) and its own record
      drops (they point at globals private to the unit).  The shared unit's
      [main] calls them right after its own registrations.
    - Closure and actor drop pairs stay one table in the shared unit.
    - A hot-reload slot id is a hidden constant [@<fn>$hr_slot] in the shared
      unit; call sites in every unit load it ([Llvm_ctx.hr_slot_id]), so a
      slot added elsewhere does not change this unit's text.

    A program with one part goes through {!Llvm_emit.emit_module} instead;
    nothing here runs for it.

    Three partitions ({!spec}).  [Count] and [By_module] are B3's: the first
    cuts [tm_fns] by position, so one new function moves others to another
    unit; the second groups by source file, in order of first appearance.
    [By_provenance] (package B4) assigns each function by where its code
    came from ({!unit_of_origins}): its membership does not move under an
    edit to another module, which is what an object store (B5) needs. *)

type spec =
  | Count of int      (* this many units, balanced by TIR size, in [tm_fns] order *)
  | By_module         (* one unit per source file *)
  | By_provenance     (* the program's unit and the stdlib's unit ({!unit_of_origins}) *)

(** MARCH_UNITS's value: [Ok None] is one unit, the default. *)
let spec_of_string (s : string) : (spec option, string) result =
  match String.trim s with
  | "" | "1" -> Ok None
  | "module" -> Ok (Some By_module)
  | "provenance" -> Ok (Some By_provenance)
  | n ->
    (match int_of_string_opt n with
     | Some k when k >= 2 && k <= 4096 -> Ok (Some (Count k))
     | _ -> Error (Printf.sprintf
                     "MARCH_UNITS must be 1, a unit count from 2 to 4096, `module` or `provenance` (got %S)" s))

let string_of_spec = function
  | Count n -> string_of_int n
  | By_module -> "module"
  | By_provenance -> "provenance"

(* ── Partition ───────────────────────────────────────────────────────── *)

let rec expr_weight (e : Tir.expr) : int =
  match e with
  | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> 1 + expr_weight a + expr_weight b
  | Tir.ELetRec (fns, b) ->
    List.fold_left (fun acc (f : Tir.fn_def) -> acc + expr_weight f.Tir.fn_body)
      (1 + expr_weight b) fns
  | Tir.ECase (_, brs, def) ->
    List.fold_left (fun acc (br : Tir.branch) -> acc + expr_weight br.Tir.br_body)
      (1 + (match def with Some d -> expr_weight d | None -> 0)) brs
  | _ -> 1

(* The source file a function came from, else its module prefix: the key
   [By_module] groups on.  Compiler glue with neither goes with the first
   unit. *)
let module_key (fn : Tir.fn_def) : string =
  match Provenance.effective_span fn.Tir.fn_name with
  | Some sp when sp.March_ast.Ast.file <> "" -> sp.March_ast.Ast.file
  | _ ->
    (match String.index_opt fn.Tir.fn_name '.' with
     | Some i when i > 0 && fn.Tir.fn_name.[0] <> '$' -> String.sub fn.Tir.fn_name 0 i
     | _ -> "")

(* ── The provenance partition (package B4) ───────────────────────────── *)

(** The units of [By_provenance], in the order they are emitted.  The
    program's unit is first, so it is the shared unit: `main`, the slot
    tables and everything else that changes with the program live with the
    program's own code. *)
type unit_id = Program_unit | Stdlib_unit

let unit_ids = [ Program_unit; Stdlib_unit ]

let unit_id_name = function Program_unit -> "program" | Stdlib_unit -> "stdlib"

let file_is_stdlib (file : string) : bool =
  file <> ""
  && March_typecheck.Typecheck_builtins.span_is_stdlib
       { March_ast.Ast.dummy_span with March_ast.Ast.file }

(** The unit of a function with these origins ({!Provenance.origin_resolver}).

    The rule: a function is in the stdlib unit when its code has at least
    one origin and every origin is a stdlib file.  Everything else is in the
    program's unit: the program's and its dependencies' own functions, a
    stdlib generic specialised at one of their types or for one of their
    lambdas, an owned clone, glue with no recorded origin, and glue that
    names no declared type at all (the drop of a `List(Int)` or of an
    anonymous record: it exists because some code uses that shape, and the
    program's unit is the one that is rebuilt anyway).

    A function's unit therefore depends on its own derivation alone.  Adding,
    removing or editing another function cannot move it. *)
let unit_of_origins (origins : string list) : unit_id =
  if origins <> [] && List.for_all file_is_stdlib origins then Stdlib_unit else Program_unit

(** The parts, each in [tm_fns] order, none empty.  Deterministic: a function
    of the TIR module and [spec] alone. *)
let partition (spec : spec) (fns : Tir.fn_def list) : Tir.fn_def list list =
  match spec with
  | Count n ->
    let weights = List.map (fun (f : Tir.fn_def) -> 8 + expr_weight f.Tir.fn_body) fns in
    let total = List.fold_left ( + ) 0 weights in
    let parts = Array.make n [] in
    let cum = ref 0 in
    List.iter2 (fun fn w ->
        let k = if total = 0 then 0 else min (n - 1) (!cum * n / total) in
        parts.(k) <- fn :: parts.(k);
        cum := !cum + w)
      fns weights;
    Array.to_list parts |> List.filter (fun l -> l <> []) |> List.map List.rev
  | By_provenance ->
    let origins = Provenance.origin_resolver () in
    let of_fn (fn : Tir.fn_def) = unit_of_origins (origins fn.Tir.fn_name) in
    (* [tm_fns] order within a unit; the units in [unit_ids] order.  A
       program with no stdlib-only code (or nothing else) is one unit. *)
    List.filter_map (fun id ->
        match List.filter (fun fn -> of_fn fn = id) fns with
        | [] -> None
        | part -> Some part)
      unit_ids
  | By_module ->
    let order = ref [] in
    let groups : (string, Tir.fn_def list ref) Hashtbl.t = Hashtbl.create 64 in
    List.iter (fun fn ->
        let k = module_key fn in
        match Hashtbl.find_opt groups k with
        | Some l -> l := fn :: !l
        | None -> Hashtbl.replace groups k (ref [ fn ]); order := k :: !order)
      fns;
    (* Glue with no key joins the first unit, wherever it first appeared. *)
    let keys = List.rev !order in
    let keys = match keys with
      | first :: rest when first <> "" && List.mem "" rest ->
        (match Hashtbl.find_opt groups "", Hashtbl.find_opt groups first with
         | Some glue, Some g -> g := !glue @ !g; Hashtbl.remove groups ""
         | _ -> ());
        first :: List.filter (fun k -> k <> "") rest
      | ks -> ks in
    List.map (fun k -> List.rev !(Hashtbl.find groups k)) keys

(* ── Cross-unit declares ─────────────────────────────────────────────── *)

(** [fn]'s [declare], with the return and parameter types of its definition
    ([Llvm_toplevel.emit_fn_body]'s header: the real kind table, and the
    uniform pointer ABI of a closure apply function). *)
let fn_declare (facts : Llvm_ctx.ctx) (fn : Tir.fn_def) : string =
  let name = Llvm_builtins.mangle_extern fn.Tir.fn_name in
  if Llvm_toplevel.memoized_module_let facts fn then
    Printf.sprintf "declare ptr @%s()\n" name
  else begin
    let apply = Tir_names.is_apply_fn fn.Tir.fn_name in
    let ret =
      let base = Llvm_ctx.llvm_ret_ty facts fn.Tir.fn_ret_ty in
      if apply && base <> "void" then "ptr" else base in
    let params = List.map (fun (v : Tir.var) ->
        let base = Llvm_ctx.llvm_param_ty ~k_table:facts.Llvm_ctx.k_table v.Tir.v_ty in
        if apply && (base = "double" || base = "i64") then "ptr" else base)
        fn.Tir.fn_params in
    Printf.sprintf "declare %s @%s(%s)\n" ret name (String.concat ", " params)
  end

let is_ident_char c =
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
  || c = '_' || c = '.' || c = '$' || c = '-'

(** Walk [text] once.  [on_def name] for the symbol a top-level line defines
    or declares ([define], [declare], [@x = …]); [on_ref name] for every other
    [@name].  A name inside a string constant counts as a reference, which
    can only add a declare nobody uses. *)
let scan_symbols (text : string) ~(on_def : string -> unit) ~(on_ref : string -> unit) : unit =
  let n = String.length text in
  let starts i s =
    let l = String.length s in
    i + l <= n && String.sub text i l = s in
  let i = ref 0 in
  let bol = ref true and def_line = ref false and first_at = ref true in
  while !i < n do
    if !bol then begin
      def_line := starts !i "define " || starts !i "declare " || text.[!i] = '@';
      first_at := true;
      bol := false
    end;
    let c = String.unsafe_get text !i in
    if c = '\n' then (bol := true; incr i)
    else if c = '@' then begin
      let j = !i + 1 in
      let name, next =
        if j < n && text.[j] = '"' then
          (match String.index_from_opt text (j + 1) '"' with
           | Some q -> String.sub text (j + 1) (q - j - 1), q + 1
           | None -> "", n)
        else begin
          let k = ref j in
          while !k < n && is_ident_char (String.unsafe_get text !k) do incr k done;
          String.sub text j (!k - j), !k
        end in
      if name <> "" then begin
        if !def_line && !first_at then on_def name else on_ref name
      end;
      first_at := false;
      i := max next (!i + 1)
    end else incr i
  done

let clo_wrap_suffix = "$clo_wrap"

(** The declares [text] needs for what other units define. *)
let cross_declares (p : Llvm_prepass.t) (by_llvm_name : (string, Tir.fn_def) Hashtbl.t)
    (text : string) : string =
  let present : (string, unit) Hashtbl.t = Hashtbl.create 4096 in
  let refs : (string, unit) Hashtbl.t = Hashtbl.create 4096 in
  scan_symbols text
    ~on_def:(fun n -> Hashtbl.replace present n ())
    ~on_ref:(fun n -> Hashtbl.replace refs n ());
  let facts = p.Llvm_prepass.p_facts in
  let b = Buffer.create 4096 in
  let done_ : (string, unit) Hashtbl.t = Hashtbl.create 256 in
  (* Functions, in program order. *)
  List.iter (fun (fn : Tir.fn_def) ->
      let n = Llvm_builtins.mangle_extern fn.Tir.fn_name in
      if Hashtbl.mem refs n && not (Hashtbl.mem present n) && not (Hashtbl.mem done_ n)
         && (match Hashtbl.find_opt by_llvm_name n with
             | Some f -> f == fn | None -> false)
      then begin
        Hashtbl.replace done_ n ();
        Buffer.add_string b (fn_declare facts fn)
      end)
    p.Llvm_prepass.p_module.Tir.tm_fns;
  (* The rest, by name: a trampoline another unit defines (only its address
     is taken here, by the drop-pair table), and the atom table. *)
  let quoted n =
    if String.for_all is_ident_char n then "@" ^ n else Printf.sprintf "@\"%s\"" n in
  Hashtbl.fold (fun n () acc ->
      if Hashtbl.mem present n || Hashtbl.mem done_ n then acc else n :: acc) refs []
  |> List.sort String.compare
  |> List.iter (fun n ->
      if String.ends_with ~suffix:clo_wrap_suffix n then
        Printf.bprintf b "declare ptr %s(ptr)\n" (quoted n)
      else if n = "march_atom_to_string" then
        Buffer.add_string b "declare ptr @march_atom_to_string(ptr)\n");
  Buffer.contents b

(* ── Assembly ────────────────────────────────────────────────────────── *)

(* Replace the first [needle] in [s] by [by]; [s] itself when absent. *)
let replace_first (s : string) ~(needle : string) ~(by : string) : string =
  let n = String.length needle and l = String.length s in
  let rec find i =
    if i + n > l then None
    else if String.unsafe_get s i = String.unsafe_get needle 0 && String.sub s i n = needle
    then Some i else find (i + 1) in
  if n = 0 then s else
  match find 0 with
  | None -> s
  | Some i -> String.sub s 0 i ^ by ^ String.sub s (i + n) (l - i - n)

let init_name (k : int) = Printf.sprintf "march_unit_init.%d" k

(** Unit [k]'s text, [k] >= 1. *)
let foreign_text (p : Llvm_prepass.t) ~(want_fn_table : bool)
    ~(tir_name_of : string -> string option) ~(defined : (string, unit) Hashtbl.t)
    (k : int) (u : Llvm_unit.unit_ir) : string =
  let m = p.Llvm_prepass.p_module and target = p.Llvm_prepass.p_target in
  let out = Buffer.create (String.length u.Llvm_unit.u_body + 65536) in
  Llvm_toplevel.emit_preamble ~target out;
  ignore (Llvm_toplevel.emit_extern_declares ~target p.Llvm_prepass.p_facts out m.Tir.tm_externs);
  Buffer.add_string out p.Llvm_prepass.p_type_decls;
  Buffer.add_string out u.Llvm_unit.u_preamble;
  Buffer.add_string out u.Llvm_unit.u_body;
  (* This unit's record drops, as [Llvm_toplevel.clo_drop_registration]
     registers the first unit's. *)
  let rec_drops =
    List.filter (fun (_, _, d) -> Hashtbl.mem defined d) u.Llvm_unit.u_rec_drops
    |> List.sort compare in
  let nr = List.length rec_drops in
  let init = Buffer.create 256 in
  if nr > 0 then begin
    let elems = String.concat ", " (List.concat_map (fun (dg, cg, drop) ->
        [ "ptr " ^ dg; "ptr " ^ cg; "ptr @" ^ Llvm_builtins.mangle_extern drop ]) rec_drops) in
    Printf.bprintf out
      "@march_rec_drop_triples = private constant [%d x ptr] [%s]\n\
       declare void @march_record_register_drops(ptr, i64)\n" (3 * nr) elems;
    Printf.bprintf init
      "  call void @march_record_register_drops(ptr @march_rec_drop_triples, i64 %d)\n" nr
  end;
  let suffix = Printf.sprintf ".%d" k in
  if want_fn_table then begin
    Buffer.add_string out "declare void @march_fn_table_register(ptr, ptr, ptr)\n";
    Printf.bprintf init
      "  call void @march_fn_table_register(ptr @march_fn_table%s, \
       ptr @march_fn_table_len%s, ptr @march_text_end%s)\n" suffix suffix suffix
  end;
  (* The init function is `noinline nounwind` glue: before the table is
     built, so it is one of the unit's (unnamed) entries. *)
  Printf.bprintf out "\ndefine hidden void @%s() noinline nounwind {\nentry:\n%s  ret void\n}\n"
    (init_name k) (Buffer.contents init);
  if want_fn_table then
    Buffer.add_string out
      (Llvm_toplevel.fn_table_block ~suffix (Buffer.contents out) tir_name_of);
  (* After the end marker: see [Llvm_shared.emit_shared]. *)
  Buffer.add_string out u.Llvm_unit.u_extra_fns;
  Buffer.add_string out u.Llvm_unit.u_ctor_desc;
  Buffer.contents out

(** How {!emit} runs work in other processes.  [fork_map ~meanwhile thunks]
    runs each thunk in its own forked child and returns what each returned, in
    order; [meanwhile] runs in the calling process while they work.  [None]
    when a child could not be started, raised, or died: {!emit} then does all
    of the work itself.  The driver supplies it ([bin/main.ml]): this library
    is also linked into the browser build and does not use [Unix]. *)
type fork_map = meanwhile:(unit -> unit) -> (unit -> string) list -> string list option

(* [items] cut into at most [n] runs of consecutive items, balanced by
   [weight], none empty: one item per run when there are no more than [n],
   otherwise an item goes to the run its midpoint falls in. *)
let balanced_runs (n : int) (weight : 'a -> int) (items : 'a list) : 'a list list =
  if List.length items <= n then List.map (fun x -> [ x ]) items
  else begin
    let total = List.fold_left (fun acc x -> acc + weight x) 0 items in
    let runs = Array.make (max 1 n) [] in
    let cum = ref 0 in
    List.iter (fun x ->
        let w = weight x in
        let k = if total = 0 then 0 else min (n - 1) ((2 * !cum + w) * n / (2 * total)) in
        runs.(k) <- x :: runs.(k);
        cum := !cum + w)
      items;
    Array.to_list runs |> List.filter (fun l -> l <> []) |> List.map List.rev
  end

(* ── Units the object store already has ──────────────────────────────── *)

(** What a build keeps about a unit it emitted, beside the unit's object, so
    that a later build can leave the unit out: the unit's record without its
    text (what the shared unit is built from), and what its emission read
    from the traced tables ({!Emit_trace}). *)
type kept = {
  k_meta : Llvm_unit.unit_ir;
  k_reads : Emit_trace.read list;
  (* The driver's summary of the unit's text ([emit_units]'s [summarize]). *)
  k_summary : string;
}

(** How {!emit_units} finds units it need not emit.  The driver supplies it
    ([bin/stage_backend.ml]); the hashing and the store are in [lib/cas].

    [sk_key view] is called once and returns the pre-emit key of a unit
    ([None]: the unit has none and is emitted):
    unit number, whether the program has function tables, the unit's own
    functions and the mutual-TCO groups it emits.  Everything else the unit's
    text depends on is [view] or process state, and the key covers it
    ({!March_cas.Unit_key}).

    [sk_find key] is what a previous build kept under [key]: the driver's
    name for the unit's IR text, and a marshalled {!kept}.

    [sk_verify]: emit every unit all the same, and report what was found for
    it ({!emitted.e_claim}); the driver fails the build on a difference. *)
type skip = {
  sk_key : Llvm_prepass.t ->
    (k:int -> want_fn_table:bool -> fns:Tir.fn_def list -> groups:Tir.fn_def list list
     -> string option);
  sk_find : string -> (string * string) option;
  sk_verify : bool;
}

(** A unit that was emitted.  [e_key] and [e_kept] are for the driver to
    store ([None] without a {!skip}).  [e_claim], under [sk_verify] only: an
    entry was found under [e_key] and its reads hold; it names the text
    [c_text] and [c_meta_same] says whether its record is the one this
    emission produced. *)
type emitted = {
  e_text : string;
  (* [summarize] of the text before [finish]; "" without one. *)
  e_summary : string;
  e_key : string option;
  e_kept : string;
  e_claim : claim option;
}
and claim = { c_text : string; c_meta_same : bool }

(** A unit of the program other than the shared one. *)
type foreign_unit =
  | Emitted of emitted
  (* Not emitted: a previous build emitted a unit with this key, and named
     its text [r_text].  [r_force ()] emits it after all (the driver calls it
     when the store no longer has the object). *)
  | Reused of { r_key : string; r_text : string; r_summary : string;
                r_force : unit -> emitted }

let strip_text (u : Llvm_unit.unit_ir) : Llvm_unit.unit_ir =
  { u with Llvm_unit.u_preamble = ""; u_body = ""; u_extra_fns = ""; u_ctor_desc = "" }

(* What a child sends back for one unit: the unit without its text, the
   unit's finished text, and its traced reads. *)
type child_unit = Llvm_unit.unit_ir * (string * string) * Emit_trace.read list

let prof_hook : (string -> unit) ref = ref (fun _ -> ())

(** Emit [p]'s program as the units [parts] (two or more): the shared unit's
    text, and the other units.

    [finish], when given, is applied to the text of every unit but the shared
    one (the driver's post-emission rewrites; it applies them to the shared
    text itself, after appending to it).  [summarize], when given, is applied
    to that text before [finish]: what the driver needs from every unit's
    text and can keep for a unit it does not emit (a shell node's signature
    list).

    With [skip], a unit other than the shared one is not emitted when a
    previous build kept a record under the unit's pre-emit key and every
    traced read in the record has the same answer now: the shared unit is
    built from the kept record, and the unit comes back as [Reused].  The
    shared unit is always emitted.

    With [fork_map] and [jobs] > 1 the units after the first are emitted in up
    to [jobs] forked children, each taking a run of consecutive units, while
    this process emits the first.  The result is the text serial emission
    gives, byte for byte:
    - a child is a copy of this process as the prepass left it, and a unit's
      text is a function of the prepass facts and its own functions (each
      unit has its own emitter context, {!Llvm_ctx.unit_ctx});
    - the one piece of process-wide state emission adds to and later code
      reads, the set of C symbols resolved ({!Llvm_builtins.called_c_symbols}:
      capability markers, the driver's link set), comes back with each unit
      and is merged before the shared unit is built;
    - a unit needs one fact about the shared unit, whether the program has
      function tables.  It is assumed to be {!Llvm_shared.fn_table_predicted};
      if the shared unit then says otherwise, everything is emitted again,
      serially, with nothing reused.
    Emission is serial, as if [jobs] were 1, under [--verify-tir] and
    [MARCH_REPR_AUDIT]: their findings accumulate in this process as units
    are emitted (the driver passes no [skip] then).  An exception in a child
    (a compiler error raised during emission) also ends in serial emission,
    which raises it here. *)
let emit_units ~emit_expr ?(fork_map : fork_map option) ?(jobs = 1) ?(finish : (string -> string) option)
    ?(summarize : (string -> string) option) ?(skip : skip option) (p : Llvm_prepass.t) (parts : Tir.fn_def list list)
  : string * foreign_unit list =
  let pu = Llvm_prepass.unit_view p in
  let m = pu.Llvm_prepass.p_module in
  let by_llvm_name : (string, Tir.fn_def) Hashtbl.t = Hashtbl.create 4096 in
  let tir_names : (string, string) Hashtbl.t = Hashtbl.create 4096 in
  let defined : (string, unit) Hashtbl.t = Hashtbl.create 4096 in
  List.iter (fun (fn : Tir.fn_def) ->
      let n = Llvm_builtins.mangle_extern fn.Tir.fn_name in
      if not (Hashtbl.mem by_llvm_name n) then Hashtbl.replace by_llvm_name n fn;
      Hashtbl.replace tir_names n fn.Tir.fn_name;
      Hashtbl.replace defined fn.Tir.fn_name ())
    m.Tir.tm_fns;
  (* What every unit's text ends with: the declares for what other units
     define, and the personality routine. *)
  let with_declares (t : string) : string =
    let t = t ^ cross_declares pu by_llvm_name t in
    if !Unwind.active then t ^ "\ndeclare i32 @__gcc_personality_v0(...)\n" else t in
  (* Hot-reload slot ids ([Llvm_ctx.hr_slot_id]): one hidden constant per
     slot some unit calls through, defined in the shared unit and declared by
     each other unit that reads it. *)
  let slot_cells (u : Llvm_unit.unit_ir) = List.sort compare u.Llvm_unit.u_hr_so_slots in
  let slot_declares (u : Llvm_unit.unit_ir) =
    String.concat "" (List.map (fun (_, g) ->
        Printf.sprintf "%s = external hidden constant i32\n" g) (slot_cells u)) in
  (* Unit [k]'s finished text and its summary, [k] >= 1. *)
  let foreign_final ~(want_fn_table : bool) (k : int) (u : Llvm_unit.unit_ir) : string * string =
    let t =
      foreign_text pu ~want_fn_table ~tir_name_of:(Hashtbl.find_opt tir_names) ~defined k u
      ^ slot_declares u in
    let t = with_declares t in
    let summary = match summarize with Some f -> f t | None -> "" in
    ((match finish with Some f -> f t | None -> t), summary) in
  (* The shared unit's text around [first], and whether the program has
     function tables.  [foreign] are the other units; only what the
     program-wide tables are built from is read from them, never their
     text. *)
  let shared_of (first : Llvm_unit.unit_ir) (foreign : Llvm_unit.unit_ir list) : string * bool =
    let shared = Llvm_shared.emit_shared ~foreign p [ first ] in
    (* The function table: where [emit_shared] builds one (a native program
       with a `main`, not a test runner), every unit has its own. *)
    let want_fn_table =
      let needle = "call void @march_fn_table_register(ptr @march_fn_table," in
      replace_first shared ~needle ~by:"" != shared in
    (* Call the other units' init functions from [main], and give the atom
       table a linkage they can reach. *)
    let shared =
      (* [main]'s prologue, in either entry point (the program's or the test
         runner's); a library with no `main` has a stub that runs nothing. *)
      let reg = "call void @march_clo_drops_register()\n" in
      let calls = String.concat "" (List.mapi (fun i _ ->
          Printf.sprintf "  call void @%s()\n" (init_name (i + 1))) foreign) in
      let s = replace_first shared ~needle:reg ~by:(reg ^ calls) in
      if s == shared
         && replace_first shared ~needle:"define i32 @main(i32 %argc, ptr %argv_ptr) {\nentry:\n  ret i32 0\n}" ~by:"" == shared
      then failwith "Llvm_units.emit: no registration call in main to attach the units' init calls to";
      let s =
        replace_first s ~needle:"define internal ptr @march_atom_to_string("
          ~by:"define hidden ptr @march_atom_to_string(" in
      s ^ String.concat "" (List.mapi (fun i _ ->
          Printf.sprintf "declare void @%s()\n" (init_name (i + 1))) foreign) in
    let shared =
      let all = List.sort_uniq compare (List.concat_map slot_cells (first :: foreign)) in
      let names = p.Llvm_prepass.p_facts.Llvm_ctx.hr_names in
      shared ^ String.concat "" (List.map (fun (n, g) ->
          match Hot_reload.Name_table.id_of names n with
          | Some id0 -> Printf.sprintf "%s = hidden constant i32 %d\n" g (id0 + 1)
          | None -> failwith ("Llvm_units.emit: no hot-reload slot for " ^ n))
          all) in
    (with_declares shared, want_fn_table) in
  let part0, rest = match parts with
    | x :: rest -> x, rest
    | [] -> invalid_arg "Llvm_units.emit: no units" in
  let rest = List.mapi (fun i part -> (i + 1, part)) rest in
  (* One unit other than the first: emitted, then finished, both under the
     unit's own recorder. *)
  let emit_recorded (part : Tir.fn_def list) : Llvm_unit.unit_ir * Emit_trace.recorder =
    let r = Emit_trace.create () in
    let u = Emit_trace.with_recorder r (fun () ->
        Llvm_unit.emit_unit ~multi:true ~emit_expr pu part) in
    (u, r) in
  let finish_recorded ~want_fn_table k (u, r) : string * string =
    Emit_trace.with_recorder r (fun () -> foreign_final ~want_fn_table k u) in
  let kept_bytes (meta : Llvm_unit.unit_ir) (reads : Emit_trace.read list) (summary : string)
    : string =
    Marshal.to_string { k_meta = meta; k_reads = reads; k_summary = summary } [] in
  (* The pre-emit keys, for a program assumed to have function tables or
     not, and what a previous build kept under each: [None] for a unit with
     no record, a damaged one, or one whose reads do not hold. *)
  let keyer = lazy (Option.map (fun sk -> sk.sk_key pu) skip) in
  let key_of ~(assumed : bool) (k, part) : string option =
    Option.bind (Lazy.force keyer) (fun key_of ->
        let in_unit = Hashtbl.create (List.length part) in
        List.iter (fun (fn : Tir.fn_def) -> Hashtbl.replace in_unit fn.Tir.fn_name ()) part;
        key_of ~k ~want_fn_table:assumed ~fns:part
          ~groups:(Llvm_unit.unit_groups ~multi:true pu in_unit)) in
  let found (key : string option) : (string * kept) option =
    match skip, key with
    | Some sk, Some key ->
      let dbg = Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None in
      (match sk.sk_find key with
       | None -> if dbg then Printf.eprintf "[emit-skip] %s: no record\n%!" key; None
       | Some (text_name, bytes) ->
         (match (Marshal.from_string bytes 0 : kept) with
          | kept when Emit_trace.holds kept.k_reads -> Some (text_name, kept)
          | kept ->
            if dbg then
              Printf.eprintf "[emit-skip] %s: %d of %d traced reads changed\n%!" key
                (List.length (List.filter (fun r -> not (Emit_trace.holds [ r ])) kept.k_reads))
                (List.length kept.k_reads);
            None
          | exception _ -> None))
    | _ -> None in
  let verify = match skip with Some sk -> sk.sk_verify | None -> false in
  let emitted_of ~key ~cand (meta : Llvm_unit.unit_ir) (reads : Emit_trace.read list)
      ((text, summary) : string * string) : emitted =
    { e_text = text; e_summary = summary; e_key = key; e_kept = kept_bytes meta reads summary;
      e_claim =
        (match cand with
         | Some (text_name, kept) when verify ->
           Some { c_text = text_name;
                  c_meta_same = kept.k_meta = meta && String.equal kept.k_summary summary }
         | _ -> None) } in
  (* A unit that was not emitted, emitted after all.  The shared unit was
     built from the kept record, so the record must be this emission's. *)
  let force ~want_fn_table ~key (k, part) (kept : kept) () : emitted =
    let u, r = emit_recorded part in
    let text = finish_recorded ~want_fn_table k (u, r) in
    let meta = strip_text u in
    if meta <> kept.k_meta || not (String.equal (snd text) kept.k_summary) then
      failwith (Printf.sprintf
        "Llvm_units.emit: unit %d was left out on a kept record that is not what \
         emitting it gives (a hole in the pre-emit key; MARCH_NO_EMIT_SKIP=1 builds \
         without it)" k);
    emitted_of ~key ~cand:None meta (Emit_trace.reads r) text in
  let serial ~(use_kept : bool) ~(assumed : bool) () : (string * foreign_unit list) option =
    !prof_hook "start";
    (* Every key before any unit is emitted, as in [parallel]: a key is a
       function of the program as the prepass left it. *)
    let looked = List.map (fun (k, part) ->
        let key = key_of ~assumed (k, part) in
        ((k, part), key, if use_kept then found key else None)) rest in
    !prof_hook "keys and lookups";
    let first = Llvm_unit.emit_unit ~multi:true ~emit_expr pu part0 in
    !prof_hook "unit 0";
    let work = List.map (fun ((k, part), key, cand) ->
        match cand with
        | Some (_, kept) when not verify ->
          Llvm_builtins.note_called_c_symbols kept.k_meta.Llvm_unit.u_called_c_symbols;
          ((k, part), key, cand, None)
        | _ -> ((k, part), key, cand, Some (emit_recorded part)))
        looked in
    !prof_hook "units";
    let metas = List.map (fun (_, _, cand, e) ->
        match e, cand with
        | Some (u, _), _ -> u
        | None, Some (_, kept) -> kept.k_meta
        | None, None -> assert false) work in
    let shared, want_fn_table = shared_of first metas in
    !prof_hook "shared";
    if want_fn_table <> assumed then None
    else
      Some (shared,
            List.map (fun ((k, part), key, cand, e) ->
                match e, cand, key with
                | Some (u, r), _, _ ->
                  let text = finish_recorded ~want_fn_table k (u, r) in
                  Emitted (emitted_of ~key ~cand (strip_text u) (Emit_trace.reads r) text)
                | None, Some (text_name, kept), Some key ->
                  Reused { r_key = key; r_text = text_name; r_summary = kept.k_summary;
                           r_force = force ~want_fn_table ~key:(Some key) (k, part) kept }
                | None, _, _ -> assert false)
              work) in
  let serial_any () : string * foreign_unit list =
    let predicted = Llvm_shared.fn_table_predicted p in
    match serial ~use_kept:true ~assumed:predicted () with
    | Some r -> r
    | None ->
      (match serial ~use_kept:false ~assumed:(not predicted) () with
       | Some r -> r
       | None -> failwith "Llvm_units.emit: the shared unit's function table is not stable") in
  let parallel (fork_map : fork_map) : string * foreign_unit list =
    let predicted = Llvm_shared.fn_table_predicted p in
    let weight (_, part) =
      List.fold_left (fun acc (f : Tir.fn_def) -> acc + 8 + expr_weight f.Tir.fn_body) 0 part in
    let looked = List.map (fun (k, part) ->
        let key = key_of ~assumed:predicted (k, part) in
        ((k, part), key, found key)) rest in
    !prof_hook "keys and lookups";
    let to_emit = List.filter_map (fun (kp, _, cand) ->
        if cand <> None && not verify then None else Some kp) looked in
    let runs = balanced_runs (max 1 (min jobs (List.length to_emit))) weight to_emit in
    let child run () : string =
      let out : child_unit list =
        List.map (fun (k, part) ->
            let u, r = emit_recorded part in
            let text = finish_recorded ~want_fn_table:predicted k (u, r) in
            (strip_text u, text, Emit_trace.reads r))
          run in
      Marshal.to_string out [] in
    let first = ref None in
    let meanwhile () = first := Some (Llvm_unit.emit_unit ~multi:true ~emit_expr pu part0) in
    let blobs =
      if to_emit = [] then (meanwhile (); Some [])
      else fork_map ~meanwhile (List.map child runs) in
    match blobs, !first with
    | None, _ | _, None -> serial_any ()
    | Some blobs, Some first ->
      let results : child_unit list =
        List.concat_map (fun b -> (Marshal.from_string b 0 : child_unit list)) blobs in
      if List.length results <> List.length to_emit then serial_any ()
      else begin
        let by_k = Hashtbl.create 16 in
        List.iter2 (fun (k, _) r -> Hashtbl.replace by_k k r) to_emit results;
        (* As serial emission leaves it: every unit's symbols resolved before
           the shared unit is built, and for the driver afterwards. *)
        let metas = List.map (fun ((k, _), _, cand) ->
            let meta = match Hashtbl.find_opt by_k k, cand with
              | Some (meta, _, _), _ -> meta
              | None, Some (_, kept) -> kept.k_meta
              | None, None -> assert false in
            Llvm_builtins.note_called_c_symbols meta.Llvm_unit.u_called_c_symbols;
            meta) looked in
        let shared, want_fn_table = shared_of first metas in
        !prof_hook "shared";
        if want_fn_table <> predicted then serial_any ()
        else
          (shared,
           List.map (fun ((k, part), key, cand) ->
               match Hashtbl.find_opt by_k k, cand, key with
               | Some (meta, text, reads), _, _ ->
                 Emitted (emitted_of ~key ~cand meta reads text)
               | None, Some (text_name, kept), Some key ->
                 Reused { r_key = key; r_text = text_name; r_summary = kept.k_summary;
                          r_force = force ~want_fn_table ~key:(Some key) (k, part) kept }
               | None, _, _ -> assert false)
             looked)
      end in
  match fork_map with
  | Some fm when jobs > 1 && List.length parts > 1
                 && not (Tir_verify.enabled ()) && not (Llvm_ctx.repr_audit_on_now ()) ->
    parallel fm
  | _ -> serial_any ()

(** {!emit_units} with nothing reused: one IR text per unit, the shared
    unit's first. *)
let emit ~emit_expr ?fork_map ?jobs ?finish (p : Llvm_prepass.t) (parts : Tir.fn_def list list)
  : string list =
  let shared, foreign = emit_units ~emit_expr ?fork_map ?jobs ?finish p parts in
  shared :: List.map (function
      | Emitted e -> e.e_text
      | Reused r -> (r.r_force ()).e_text) foreign
