(* The facts behind `forge test --affected` (march --compile --test
   --test-facts): the lowered test program as a graph a rule can walk.

   They are read from the TIR just before the optimiser ([Contract_pipeline]'s
   [pre_opt]), not from the source.  There, every interface call names its
   impl, every lambda is a function with a name, and a module-level `let` is
   a function too, so "test T can reach D" has no hole for a closure or a
   dispatch: what is not in this graph is not in the binary.

   One fact per line, tab-separated, after a `schema` line:

     build  ID                       compiler, runtime and flags; any change means "run everything"
     def    NAME HASH                a function or `type:NAME`, and the hash of its OWN definition
     uses   NAME NAME                a name its definition mentions
     cap    NAME CAPABILITY          a builtin or foreign function it calls directly
     at     NAME LABEL FILE LINE     what to call it in a message
     test   INDEX NAME DISPLAY       the runner's position of a test, and its function

   A definition's hash does not cover what it calls: the rules follow `uses`.
   It leaves out source positions (the report header of a test and of an
   assertion, a panic's line), so moving code up or down a file changes no
   hash. *)

module Tir = March_tir.Tir
module N = March_tir.Tir_names
module SSet = Set.Make (String)

let schema = 1

(* MARCH_PROP_SEED and MARCH_SKIP_PROPERTIES, read by every property test.
   They are forge's own switches (`--seed`, `--skip-properties`), not an input
   of the program, so this one read of the environment is not reported. *)
let own_switch_reader = "Check.env_or_none"

(* ── What a definition mentions ─────────────────────────────────────── *)

type acc = { mutable names : SSet.t; mutable types : SSet.t; mutable ctors : SSet.t }

let rec ty acc : Tir.ty -> unit = function
  | Tir.TInt | Tir.TFloat | Tir.TBool | Tir.TString | Tir.TUnit | Tir.TVar _ -> ()
  | Tir.TTuple ts -> List.iter (ty acc) ts
  | Tir.TRecord fs -> List.iter (fun (_, t) -> ty acc t) fs
  | Tir.TCon (n, args) -> acc.types <- SSet.add n acc.types; List.iter (ty acc) args
  | Tir.TFn (ps, r) -> List.iter (ty acc) ps; ty acc r
  | Tir.TPtr t -> ty acc t

(* Every name is recorded, a local's too: a local that has the name of a
   definition adds an edge that is not needed, and a missed one would skip a
   test. *)
let var acc (v : Tir.var) = acc.names <- SSet.add v.Tir.v_name acc.names; ty acc v.Tir.v_ty

let atom acc : Tir.atom -> unit = function
  | Tir.AVar v -> var acc v
  | Tir.ADefRef d -> acc.names <- SSet.add d.Tir.did_name acc.names
  | Tir.ALit _ -> ()

let rec expr acc (e : Tir.expr) : unit =
  let atoms = List.iter (atom acc) in
  match e with
  | Tir.EAtom a | Tir.EField (a, _) | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
  | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a -> atom acc a
  | Tir.EApp (f, args) -> var acc f; atoms args
  | Tir.ECallPtr (f, args) -> atoms (f :: args)
  | Tir.ELet (v, a, b) -> var acc v; expr acc a; expr acc b
  | Tir.ELetRec (fns, body) -> List.iter (fn_def acc) fns; expr acc body
  | Tir.ECase (s, brs, d) ->
    atom acc s;
    List.iter (fun (br : Tir.branch) ->
        acc.ctors <- SSet.add br.Tir.br_tag acc.ctors;
        List.iter (var acc) br.Tir.br_vars;
        expr acc br.Tir.br_body) brs;
    Option.iter (expr acc) d
  | Tir.ETuple xs -> atoms xs
  | Tir.ERecord fs -> atoms (List.map snd fs)
  | Tir.EUpdate (a, fs) -> atoms (a :: List.map snd fs)
  | Tir.EAlloc (t, xs) | Tir.EStackAlloc (t, xs) -> ty acc t; atoms xs
  | Tir.EReuse (a, t, xs) -> ty acc t; atoms (a :: xs)
  | Tir.EAllocHole (tok, t, xs, _) -> ty acc t; Option.iter (atom acc) tok; atoms xs
  | Tir.ESetField (o, _, v) -> atoms [ o; v ]
  | Tir.ESeq (a, b) -> expr acc a; expr acc b

and fn_def acc (fd : Tir.fn_def) =
  List.iter (var acc) fd.Tir.fn_params;
  ty acc fd.Tir.fn_ret_ty;
  expr acc fd.Tir.fn_body

(* ── A definition without its source positions ──────────────────────── *)

(* The report text of a test, an assertion and a property holds a line number and the
   source line.  It decides what a FAILURE prints, never whether a test
   passes, and a test that failed runs again whatever its hash. *)
let is_report_call n =
  n = "__test_header" || n = "__assert_fail"
  || N.strip_specialization_suffix n = "Check.all_reported"

let rec no_positions (e : Tir.expr) : Tir.expr =
  match e with
  | Tir.EApp (f, args) when is_report_call f.Tir.v_name ->
    Tir.EApp (f, List.map (function
        | Tir.ALit (March_ast.Ast.LitString _) -> Tir.ALit (March_ast.Ast.LitString "")
        | a -> a) args)
  | Tir.ELet (v, a, b) -> Tir.ELet (v, no_positions a, no_positions b)
  | Tir.ESeq (a, b) -> Tir.ESeq (no_positions a, no_positions b)
  | Tir.ELetRec (fns, b) ->
    Tir.ELetRec (List.map (fun fd -> { fd with Tir.fn_body = no_positions fd.Tir.fn_body }) fns,
                 no_positions b)
  | Tir.ECase (s, brs, d) ->
    Tir.ECase (s, List.map (fun (br : Tir.branch) ->
        { br with Tir.br_body = no_positions br.Tir.br_body }) brs, Option.map no_positions d)
  | e -> e

(* ── Names for people ───────────────────────────────────────────────── *)

let dispatch_prefix = "__march_dispatch_"

let label ~(test : string -> bool) (name : string) : string =
  let strip n =
    let n = N.strip_specialization_suffix n in
    if String.starts_with ~prefix:dispatch_prefix n then
      let k = String.length dispatch_prefix in
      "the builtin " ^ String.sub n k (String.length n - k)
    else if N.is_iface_mangled n then
      (* `Iface$Ty.method` reads as `Iface(Ty).method`. *)
      match String.index_opt n '$', String.rindex_opt n '.' with
      | Some i, Some j when j > i ->
        Printf.sprintf "%s(%s)%s" (String.sub n 0 i) (String.sub n (i + 1) (j - i - 1))
          (String.sub n j (String.length n - j))
      | _ -> n
    else n in
  match March_tir.Provenance.find name with
  | Some { March_tir.Provenance.host = Some h; _ } when h <> name && N.is_apply_fn name ->
    "a function inside " ^ (if test h then "the test" else strip h)
  | _ -> strip name

(* A path under the directory the build runs in, as the user writes it. *)
let relative file =
  let root = Sys.getcwd () ^ "/" in
  if String.starts_with ~prefix:root file then
    String.sub file (String.length root) (String.length file - String.length root)
  else file

let escape s =
  let b = Buffer.create (String.length s) in
  String.iter (function
      | '\\' -> Buffer.add_string b "\\\\" | '\t' -> Buffer.add_string b "\\t"
      | '\n' -> Buffer.add_string b "\\n" | '\r' -> Buffer.add_string b "\\r"
      | c -> Buffer.add_char b c) s;
  Buffer.contents b

(* The last component of a dotted name. *)
let short n =
  match String.rindex_opt n '.' with
  | Some i -> String.sub n (i + 1) (String.length n - i - 1)
  | None -> n

(** [render ~build ~hash_fn ~hash_type m]: the facts of the test program [m].
    The two hashes are [March_cas]'s, passed in so this library does not
    link it. *)
let render ~(build : string) ~(hash_fn : Tir.fn_def -> string)
    ~(hash_type : Tir.type_def -> string) (m : Tir.tir_module) : string =
  let b = Buffer.create 65536 in
  let line fields = Buffer.add_string b (String.concat "\t" (List.map escape fields)); Buffer.add_char b '\n' in
  line [ "schema"; string_of_int schema ];
  line [ "build"; build ];
  let fns = Hashtbl.create 1024 in
  List.iter (fun (f : Tir.fn_def) -> Hashtbl.replace fns f.Tir.fn_name ()) m.Tir.tm_fns;
  let externs = Hashtbl.create 16 in
  List.iter (fun (e : Tir.extern_decl) ->
      Hashtbl.replace externs e.Tir.ed_march_name (); Hashtbl.replace externs e.Tir.ed_c_name ())
    m.Tir.tm_externs;
  let type_name = function
    | Tir.TDVariant (n, _) | Tir.TDRecord (n, _) | Tir.TDClosure (n, _) -> n in
  (* A type is named by itself, or by one of its constructors (an allocation
     carries the constructor's name).  Its short name finds it as well: a
     builtin compares and prints a value by looking at the declaration, under
     whichever spelling the value's type has. *)
  let types : (string, string) Hashtbl.t = Hashtbl.create 256 in
  let ctors : (string, string) Hashtbl.t = Hashtbl.create 256 in
  let add tbl k v = if not (List.mem v (Hashtbl.find_all tbl k)) then Hashtbl.add tbl k v in
  List.iter (fun td ->
      let n = type_name td in
      add types n n; add types (short n) n;
      match td with
      | Tir.TDVariant (_, cs) ->
        List.iter (fun (c, _) -> add ctors c n; add ctors (short c) n; add ctors (n ^ "." ^ short c) n) cs
      | Tir.TDRecord _ | Tir.TDClosure _ -> ()) m.Tir.tm_types;
  let types_of n =
    match Hashtbl.find_all types n with
    | _ :: _ as l -> l
    | [] ->
      match Hashtbl.find_all ctors n with
      | _ :: _ as l -> l
      | [] -> Hashtbl.find_all types (short n) @ Hashtbl.find_all ctors (short n) in
  let ty_key n = "type:" ^ n in
  let mentions acc self =
    let named = SSet.filter (fun n -> Hashtbl.mem fns n) acc.names in
    let tys =
      SSet.fold (fun n s -> List.fold_left (fun s t -> SSet.add (ty_key t) s) s (types_of n))
        acc.types SSet.empty in
    let tys =
      SSet.fold (fun c s ->
          List.fold_left (fun s t -> SSet.add (ty_key t) s) s (Hashtbl.find_all ctors c))
        acc.ctors tys in
    SSet.remove self (SSet.union named tys) in
  let fresh () = { names = SSet.empty; types = SSet.empty; ctors = SSet.empty } in
  let uses self s = SSet.iter (fun d -> line [ "uses"; self; d ]) s in
  let has n = Hashtbl.mem fns n in
  let tests = Hashtbl.create 64 in
  List.iter (fun (f, d) -> Hashtbl.replace tests f d) m.Tir.tm_tests;
  (* What a test uses without calling it: `setup`, `setup_all`, and any
     function the runtime calls by name.  There is no other hidden use: a
     function that only the emitter or the runtime knew about would have been
     removed by dead-code elimination, and the link would fail.  The project's
     own `main` is kept in the binary too, but a test runner never calls it. *)
  let always =
    List.filter (fun n -> has n && not (Hashtbl.mem tests n))
      (N.setup_fn_name :: N.setup_all_fn_name :: m.Tir.tm_exports) in
  List.iter (fun (f : Tir.fn_def) ->
      let n = f.Tir.fn_name in
      line [ "def"; n; hash_fn { f with Tir.fn_body = no_positions f.Tir.fn_body } ];
      let acc = fresh () in
      fn_def acc f;
      let own_switch = N.strip_specialization_suffix n = own_switch_reader in
      uses n (SSet.filter (fun d ->
          not (own_switch && March_typecheck.Io_ops_gen.is_dispatch_name d)) (mentions acc n));
      if Hashtbl.mem tests n then List.iter (fun s -> line [ "uses"; n; s ]) always;
      if not own_switch then begin
        let caps =
          SSet.fold (fun callee s ->
              if has callee then s
              else if Hashtbl.mem externs callee then SSet.add "IO.Foreign" s
              else match March_tir.Cap_attrib.cap_of_call callee with
                | Some c -> SSet.add c s
                | None -> s) acc.names SSet.empty in
        SSet.iter (fun c -> line [ "cap"; n; c ]) caps
      end;
      let file, ln =
        match March_tir.Provenance.effective_span n with
        | Some sp when not (March_typecheck.Io_ops_gen.is_dispatch_name n) ->
          relative (March_tir.Provenance.display_file sp.March_ast.Ast.file), sp.March_ast.Ast.start_line
        | _ -> "", 0 in
      line [ "at"; n; (match Hashtbl.find_opt tests n with Some d -> d | None -> label ~test:(Hashtbl.mem tests) n);
             file; string_of_int ln ]) m.Tir.tm_fns;
  List.iter (fun td ->
      let n = type_name td in
      line [ "def"; ty_key n; hash_type td ];
      let acc = fresh () in
      (match td with
       | Tir.TDVariant (_, cs) -> List.iter (fun (_, ts) -> List.iter (ty acc) ts) cs
       | Tir.TDRecord (_, fs) -> List.iter (fun (_, t) -> ty acc t) fs
       | Tir.TDClosure (_, ts) -> List.iter (ty acc) ts);
      uses (ty_key n) (mentions acc (ty_key n));
      line [ "at"; ty_key n; (if N.is_clo_struct n then "a closure" else "type " ^ n); ""; "0" ]) m.Tir.tm_types;
  List.iteri (fun i (f, d) -> line [ "test"; string_of_int i; f; d ]) m.Tir.tm_tests;
  Buffer.contents b
