(** SCRATCH, NOT FOR MERGING (experiment S2 of
    specs/plans/2026-12-29-resident-compiler-plan.md).

    Records, for each pass and each function, the time the pass spent on that
    function and a digest of everything it read about it.  Two builds'
    records are compared by scripts/scratch/reuse_report.py.

    REUSE_PROBE=time    times only (cheap: two clock reads per function)
    REUSE_PROBE=digest  times, input digests and output digests
    REUSE_PROBE=cost    what a cache would pay to build its keys: raw digests
                        only, each remembered for the physical value
    REUSE_PROBE=chain   as cost, for chained keys: a function's own digest, its
                        callees' digests and its lists of names and types come
                        from the step before, so only looking the facts up and
                        digesting them is timed; the lists go to <out>.sum
    REUSE_PROBE=dump    as digest, and writes the final TIR to <out>.tir
    REUSE_PROBE_OUT     the file to write

    The names do not start with MARCH_: every MARCH_ variable is in the
    typecheck layer's key.

    A row's input is [own] (the function itself) and [facts] (what the pass
    reads from outside it).  Each is digested twice: with the names as they
    are, and with compiler-minted numbers replaced by their order of first
    appearance in the function.  The output is digested too, which checks the
    facts: two rows of one pass with one input must have one output. *)

type mode = Off | Time | Dig | Cost

let mode = match Sys.getenv_opt "REUSE_PROBE" with
  | Some "time" -> Time | Some ("cost" | "chain") -> Cost | Some ("digest" | "dump") -> Dig | _ -> Off
let on = mode <> Off
let cost = mode = Cost
let chain = Sys.getenv_opt "REUSE_PROBE" = Some "chain"
let dig = mode = Dig || cost
let dump = Sys.getenv_opt "REUSE_PROBE" = Some "dump"
let out_path = Option.value ~default:"/dev/null" (Sys.getenv_opt "REUSE_PROBE_OUT")

let now = Unix.gettimeofday
let rows = Buffer.create (if on then 1 lsl 24 else 16)

(* Seconds spent in the instrument itself, and in per-function work. *)
let self_s = ref 0.
let fns_s = ref 0.

(** What a pass reads. *)
type item =
  | S of string                (* a literal: a flag, a count *)
  | N of string                (* a name *)
  | T of Tir.ty
  | V of Tir.var
  | E of Tir.expr
  | F of Tir.fn_def
  | D of Tir.type_def
  | A of Obj.t                 (* an AST value *)

(* ── Digests ─────────────────────────────────────────────────────────── *)

let b = Buffer.create 65536
let is_digit c = c >= '0' && c <= '9'

(* Compiler-minted: has a [$], or is a type variable's [_<digits>]. *)
let minted n =
  String.contains n '$'
  || (String.length n >= 2 && n.[0] = '_' && is_digit n.[1])
  || (let rec go i = i + 3 < String.length n
                     && ((n.[i] = 'V' && n.[i+1] = '_' && n.[i+2] = '_' && is_digit n.[i+3])
                         || go (i + 1)) in go 0)

let stem_tbl : (string, string) Hashtbl.t = Hashtbl.create 4096
let stem n =
  match Hashtbl.find_opt stem_tbl n with
  | Some s -> s
  | None ->
    let sb = Buffer.create (String.length n) in
    let prev = ref false in
    String.iter (fun c ->
        if is_digit c then (if not !prev then Buffer.add_char sb '#'; prev := true)
        else (Buffer.add_char sb c; prev := false)) n;
    let s = Buffer.contents sb in
    Hashtbl.replace stem_tbl n s; s

(* name -> its number among the names of this stem met so far. *)
let seen : (string, int) Hashtbl.t = Hashtbl.create 256
let stems : (string, int) Hashtbl.t = Hashtbl.create 256

let norm_name n =
  if not (minted n) then n
  else begin
    let s = stem n in
    let k = match Hashtbl.find_opt seen n with
      | Some k -> k
      | None ->
        let k = Option.value ~default:0 (Hashtbl.find_opt stems s) in
        Hashtbl.replace stems s (k + 1); Hashtbl.replace seen n k; k in
    s ^ "@" ^ string_of_int k
  end

let norm = ref false
let str s = Buffer.add_int32_le b (Int32.of_int (String.length s)); Buffer.add_string b s
let name n = str (if !norm then norm_name n else n)
let tag c = Buffer.add_char b c
let list f l = Buffer.add_int32_le b (Int32.of_int (List.length l)); List.iter f l

let rec ty = function
  | Tir.TInt -> tag 'i' | Tir.TFloat -> tag 'f' | Tir.TBool -> tag 'b'
  | Tir.TString -> tag 's' | Tir.TUnit -> tag 'u'
  | Tir.TTuple l -> tag 't'; list ty l
  | Tir.TRecord fs -> tag 'r'; list (fun (n, t) -> str n; ty t) fs
  | Tir.TCon (n, l) -> tag 'c'; name n; list ty l
  | Tir.TFn (l, r) -> tag 'l'; list ty l; ty r
  | Tir.TPtr t -> tag 'p'; ty t
  | Tir.TVar n -> tag 'v'; name n
let var (v : Tir.var) =
  name v.Tir.v_name; ty v.Tir.v_ty;
  tag (match v.Tir.v_lin with Tir.Lin -> 'L' | Tir.Aff -> 'A' | Tir.Unr -> 'U')
let atom = function
  | Tir.AVar v -> tag 'V'; var v
  | Tir.ADefRef d -> tag 'D'; name d.Tir.did_name; str d.Tir.did_hash
  | Tir.ALit l -> tag 'I'; str (March_ast.Ast.show_literal l)
let atoms = list atom
let fields = list (fun (n, a) -> str n; atom a)
let rec expr = function
  | Tir.EAtom a -> tag 'a'; atom a
  | Tir.EApp (v, l) -> tag 'A'; var v; atoms l
  | Tir.ECallPtr (a, l) -> tag 'C'; atom a; atoms l
  | Tir.ELet (v, x, y) -> tag 'L'; var v; expr x; expr y
  | Tir.ELetRec (fs, x) -> tag 'R'; list fn fs; expr x
  | Tir.ECase (a, brs, d) ->
    tag 'S'; atom a;
    list (fun (br : Tir.branch) -> name br.Tir.br_tag; list var br.Tir.br_vars; expr br.Tir.br_body) brs;
    (match d with None -> tag '0' | Some e -> tag '1'; expr e)
  | Tir.ETuple l -> tag 'T'; atoms l
  | Tir.ERecord fs -> tag 'E'; fields fs
  | Tir.EField (a, n) -> tag 'F'; atom a; str n
  | Tir.EUpdate (a, fs) -> tag 'U'; atom a; fields fs
  | Tir.EAlloc (t, l) -> tag 'H'; ty t; atoms l
  | Tir.EStackAlloc (t, l) -> tag 'K'; ty t; atoms l
  | Tir.EFree a -> tag 'x'; atom a
  | Tir.EIncRC a -> tag '+'; atom a
  | Tir.EDecRC a -> tag '-'; atom a
  | Tir.EAtomicIncRC a -> tag '*'; atom a
  | Tir.EAtomicDecRC a -> tag '/'; atom a
  | Tir.EReuse (a, t, l) -> tag 'W'; atom a; ty t; atoms l
  | Tir.ESeq (x, y) -> tag ';'; expr x; expr y
  | Tir.EAllocHole (o, t, l, h) ->
    tag 'O'; (match o with None -> tag '0' | Some a -> tag '1'; atom a); ty t; atoms l;
    str (string_of_int h)
  | Tir.ESetField (o, i, v) -> tag '='; atom o; str (string_of_int i); atom v
and fn (f : Tir.fn_def) =
  tag 'N'; name f.Tir.fn_name; list var f.Tir.fn_params; ty f.Tir.fn_ret_ty;
  tag (match f.Tir.fn_kind with
      | Tir.FnNormal -> 'n' | Tir.FnLambda -> 'l' | Tir.FnJoinPoint -> 'j'
      | Tir.FnApply -> 'a' | Tir.FnFused -> 'f');
  expr f.Tir.fn_body
let type_def = function
  | Tir.TDVariant (n, cs) -> tag 'v'; name n; list (fun (c, l) -> str c; list ty l) cs
  | Tir.TDRecord (n, fs) -> tag 'r'; name n; list (fun (f, t) -> str f; ty t) fs
  | Tir.TDClosure (n, l) -> tag 'c'; name n; list ty l

(* An AST value by its shape.  A block of a string and four ints is a span. *)
let is_span o =
  Obj.tag o = 0 && Obj.size o = 5 && Obj.is_block (Obj.field o 0)
  && Obj.tag (Obj.field o 0) = Obj.string_tag
  && (let ok = ref true in
      for i = 1 to 4 do if Obj.is_block (Obj.field o i) then ok := false done; !ok)
let rec obj (o : Obj.t) =
  if Obj.is_int o then (tag '#'; Buffer.add_int64_le b (Int64.of_int (Obj.obj o : int)))
  else if Obj.tag o = Obj.string_tag then (tag '"'; str (Obj.obj o : string))
  else if Obj.tag o = Obj.double_tag then (tag '.'; Buffer.add_int64_le b (Int64.bits_of_float (Obj.obj o : float)))
  else if Obj.tag o >= Obj.no_scan_tag then tag '?'
  else if !norm && is_span o then ()
  else begin
    tag '('; Buffer.add_uint8 b (Obj.tag o land 255);
    Buffer.add_int32_le b (Int32.of_int (Obj.size o));
    for i = 0 to Obj.size o - 1 do obj (Obj.field o i) done
  end

let item = function
  | A o -> tag 'O'; obj o
  | S s -> tag 'S'; str s | N n -> tag 'N'; name n | T t -> tag 'T'; ty t
  | V v -> tag 'V'; var v | E e -> tag 'E'; expr e | F f -> tag 'F'; fn f
  | D d -> tag 'D'; type_def d

let last_bytes = ref 0
let digest1 ~normalise (items : item list) : string =
  Buffer.clear b;
  norm := normalise;
  if normalise then (Hashtbl.reset seen; Hashtbl.reset stems);
  List.iter item items;
  last_bytes := Buffer.length b;
  String.sub (Digest.to_hex (Digest.string (Buffer.contents b))) 0 16

(* The own part first, then the facts, under one numbering: a fact about a
   name of the body keeps its tie to it. *)
(* Cost mode: the digest of a function or a type closure, once per value. *)
let fn_memo : (string, Tir.fn_def * string) Hashtbl.t = Hashtbl.create 8192
let raw_digest items = Buffer.clear b; norm := false; List.iter item items; Digest.string (Buffer.contents b)
let fn_digest (f : Tir.fn_def) =
  match Hashtbl.find_opt fn_memo f.Tir.fn_name with
  | Some (g, d) when g == f -> d
  | _ -> let d = raw_digest [ F f ] in Hashtbl.replace fn_memo f.Tir.fn_name (f, d); d
let key_of items =
  let small = List.map (function F f -> S (fn_digest f) | i -> i) items in
  raw_digest small

let digests own facts =
  if cost then (ignore (Sys.opaque_identity (key_of (own @ facts))); ("-", "-", "-", "-", 0)) else
  let r = digest1 ~normalise:false own in
  let bytes = !last_bytes in
  let rf = if facts = [] then "-" else digest1 ~normalise:false facts in
  let n = digest1 ~normalise:true own in
  let nf = if facts = [] then "-" else digest1 ~normalise:true (own @ facts) in
  (r, rf, n, nf, bytes)

(* ── Facts ───────────────────────────────────────────────────────────── *)

module SS = Set.Make (String)

(** Every name [fd] mentions as a callee or a value, sorted.  A superset of
    what a pass looks up. *)
let names_cache : (string, Tir.fn_def * string list * string list) Hashtbl.t = Hashtbl.create 4096

let scan (fd : Tir.fn_def) : string list * string list =
  match Hashtbl.find_opt names_cache fd.Tir.fn_name with
  | Some (g, ns, ts) when g == fd -> (ns, ts)
  | _ ->
    let ns = ref SS.empty and ts = ref SS.empty in
    let rec ty = function
      | Tir.TCon (n, l) -> ts := SS.add n !ts; List.iter ty l
      | Tir.TTuple l -> List.iter ty l
      | Tir.TRecord fs -> List.iter (fun (_, t) -> ty t) fs
      | Tir.TFn (l, r) -> List.iter ty l; ty r
      | Tir.TPtr t -> ty t
      | _ -> () in
    let var (v : Tir.var) = ty v.Tir.v_ty in
    let atom = function
      | Tir.AVar v -> ns := SS.add v.Tir.v_name !ns; var v
      | Tir.ADefRef d -> ns := SS.add d.Tir.did_name !ns
      | Tir.ALit _ -> () in
    let atoms = List.iter atom in
    let rec expr = function
      | Tir.EAtom a | Tir.EField (a, _) | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
      | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a -> atom a
      | Tir.EApp (v, l) -> ns := SS.add v.Tir.v_name !ns; var v; atoms l
      | Tir.ECallPtr (a, l) -> atom a; atoms l
      | Tir.ELet (v, x, y) -> var v; expr x; expr y
      | Tir.ELetRec (fs, x) -> List.iter fn fs; expr x
      | Tir.ECase (a, brs, d) ->
        atom a;
        List.iter (fun (br : Tir.branch) -> List.iter var br.Tir.br_vars; expr br.Tir.br_body) brs;
        Option.iter expr d
      | Tir.ETuple l -> atoms l
      | Tir.ERecord fs -> List.iter (fun (_, a) -> atom a) fs
      | Tir.EUpdate (a, fs) -> atom a; List.iter (fun (_, a) -> atom a) fs
      | Tir.EAlloc (t, l) | Tir.EStackAlloc (t, l) -> ty t; atoms l
      | Tir.EReuse (a, t, l) -> atom a; ty t; atoms l
      | Tir.ESeq (x, y) -> expr x; expr y
      | Tir.EAllocHole (o, t, l, _) -> Option.iter atom o; ty t; atoms l
      | Tir.ESetField (o, _, v) -> atom o; atom v
    and fn (f : Tir.fn_def) =
      List.iter var f.Tir.fn_params; ty f.Tir.fn_ret_ty; expr f.Tir.fn_body in
    fn fd;
    let r = (SS.elements !ns, SS.elements !ts) in
    Hashtbl.replace names_cache fd.Tir.fn_name (fd, fst r, snd r); r

let names fd = fst (scan fd)

(** One fact per name [fd] mentions, where [f] has one. *)
let per_name (fd : Tir.fn_def) (f : string -> item list) : item list =
  List.concat_map (fun n -> match f n with [] -> [] | l -> N n :: l) (names fd)

(* The definitions of the types [fd] mentions, and of the types those
   mention.  A name is looked up as written and by its last segment, as the
   compiler's own bare-name fallbacks do. *)
let closure_reset : (string, string) Hashtbl.t ref = ref (Hashtbl.create 1)
let types_of : Tir.type_def list ref = ref []
let type_index : (string, Tir.type_def) Hashtbl.t = Hashtbl.create 1024
let type_reach : (string, SS.t) Hashtbl.t = Hashtbl.create 1024
let def_name = function
  | Tir.TDVariant (n, _) | Tir.TDRecord (n, _) | Tir.TDClosure (n, _) -> n
let short n = match String.rindex_opt n '.' with
  | Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n

let set_types (ts : Tir.type_def list) =
  if dig && !types_of != ts then begin
    types_of := ts;
    Hashtbl.reset type_index; Hashtbl.reset type_reach; Hashtbl.reset !closure_reset;
    List.iter (fun d ->
        let n = def_name d in
        Hashtbl.add type_index n d;
        if short n <> n then Hashtbl.add type_index (short n) d) ts
  end

let closure_memo : (string, string) Hashtbl.t = Hashtbl.create 1024
let () = closure_reset := closure_memo
let rec types (fd : Tir.fn_def) : item list =
  if cost then List.map (fun n -> match Hashtbl.find_opt closure_memo n with
      | Some d -> S d
      | None -> let d = raw_digest (types_from [ n ]) in Hashtbl.replace closure_memo n d; S d) (snd (scan fd))
  else types_from (snd (scan fd))

and types_from (roots : string list) : item list =
  let seen = ref SS.empty and out = ref [] in
  let rec go n =
    if not (SS.mem n !seen) then begin
      seen := SS.add n !seen;
      List.iter (fun d ->
          out := D d :: !out;
          let rec ty = function
            | Tir.TCon (n, l) -> go n; List.iter ty l
            | Tir.TTuple l -> List.iter ty l
            | Tir.TRecord fs -> List.iter (fun (_, t) -> ty t) fs
            | Tir.TFn (l, r) -> List.iter ty l; ty r
            | Tir.TPtr t -> ty t
            | _ -> () in
          match d with
          | Tir.TDVariant (_, cs) -> List.iter (fun (_, l) -> List.iter ty l) cs
          | Tir.TDRecord (_, fs) -> List.iter (fun (_, t) -> ty t) fs
          | Tir.TDClosure (_, l) -> List.iter ty l)
        (Hashtbl.find_all type_index n)
    end in
  List.iter go roots;
  List.rev !out

let flag b = S (if b then "1" else "0")
let modes (a : bool array option) =
  match a with
  | None -> S "none"
  | Some a -> S (String.init (Array.length a) (fun i -> if a.(i) then 'b' else 'o'))

(* ── Recording ───────────────────────────────────────────────────────── *)

let cur = ref "-"

(* chain: step, function, key, output digest, names, types. *)
let sums : (string * string * string * string * string list * string list) list ref = ref []
let costs : (string, float * int) Hashtbl.t = Hashtbl.create 64
let cost_add step dt =
  let k = !cur ^ "/" ^ step in
  let a, n = Option.value ~default:(0., 0) (Hashtbl.find_opt costs k) in
  Hashtbl.replace costs k (a +. dt, n + 1)

(* Time mode: rows are kept as values and printed at the end, and what
   keeping one costs is the instrument's time, not the pass's. *)
let trows : (string * string * string * float) list ref = ref []
let log_time step fname dt =
  let a = now () in
  trows := (!cur, step, fname, dt) :: !trows;
  (* One clock read of the pair around the work, and this one. *)
  self_s := !self_s +. 2. *. (now () -. a)

let row ~step ~fname ~dt (r, rf, n, nf, bytes) (or_, _, on_, _, obytes) =
  if not cost then Printf.bprintf rows "F\t%s/%s\t%s\t%.2f\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%d\n"
    !cur step fname (dt *. 1e6) r rf n nf or_ on_ bytes obytes

(* [dump]: every output, for the storage measurements. *)
let outs : (string * string * Tir.fn_def list) list ref = ref []

let none = ("-", "-", "-", "-", 0)
let no_facts () = []

(** Run [f ()], the work [step] of the current pass does for one function.
    [own]: the function.  [facts]: what else the work reads, asked before it;
    [late]: the same, asked after it (for facts traced while it runs). *)
let work ?(facts = no_facts) ?(late = no_facts) ~step ~(own : unit -> item list)
    ~(out : 'a -> item list) (fname : string) (f : unit -> 'a) : 'a =
  match mode with
  | Off -> f ()
  | Time ->
    let f0 = !fns_s and z0 = !self_s in
    let t0 = now () in
    let r = f () in
    (* A row nested in this one keeps its own time. *)
    let dt = now () -. t0 -. (!fns_s -. f0) -. (!self_s -. z0) in
    fns_s := !fns_s +. dt;
    log_time step fname dt;
    r
  | Cost when chain ->
    let own = own () in
    let pre = facts () in
    ignore (key_of (own @ pre));            (* fills the digest and list memos *)
    let od = [ S (key_of own) ] in
    let t0 = now () in
    let pre = facts () in
    let k = if pre = [] then "" else key_of (od @ pre) in
    if pre <> [] then cost_add step (now () -. t0);
    let r = f () in
    (match late () with [] -> () | l -> ignore (key_of l);
      let t0 = now () in ignore (Sys.opaque_identity (key_of l)); cost_add step (now () -. t0));
    if pre <> [] then begin
      let ns, ts = match own with [ F fd ] -> scan fd | _ -> ([], []) in
      sums := (!cur ^ "/" ^ step, fname, k, key_of (out r), ns, ts) :: !sums
    end;
    r
  | Cost ->
    let t0 = now () in
    let own = own () in
    let pre = facts () in
    ignore (Sys.opaque_identity (key_of (own @ pre)));
    let t1 = now () in
    let r = f () in
    let t2 = now () in
    (match late () with [] -> () | l -> ignore (Sys.opaque_identity (key_of l)));
    cost_add step (t1 -. t0 +. (now () -. t2));
    r
  | Dig ->
    let s0 = now () and self0 = !self_s in
    let own = own () and pre = facts () in
    self_s := self0;
    let f0 = !fns_s in
    let t0 = now () in
    let r = f () in
    let t1 = now () in
    let inner = !self_s -. self0 in
    let d_in = digests own (pre @ late ()) in
    let o = out r in
    if dump then outs := (!cur ^ "/" ^ step, fname, List.filter_map (function F f -> Some f | _ -> None) o) :: !outs;
    let d_out = digests o [] in
    let dt = t1 -. t0 -. inner -. (!fns_s -. f0) in
    row ~step ~fname ~dt d_in d_out;
    fns_s := !fns_s +. dt;
    self_s := !self_s +. (t0 -. s0) +. (now () -. t1);
    r

(** The common case: a function to a function. *)
let fn_ ?facts ?late step (f : Tir.fn_def -> Tir.fn_def) (fd : Tir.fn_def) : Tir.fn_def =
  if not on then f fd
  else work ?facts ?late ~step ~own:(fun () -> [ F fd ]) ~out:(fun r -> [ F r ])
      fd.Tir.fn_name (fun () -> f fd)

(** A fact of the function alone. *)
let scan_ step (f : Tir.fn_def -> 'a) (fd : Tir.fn_def) : 'a =
  if not on then f fd
  else work ~step ~own:(fun () -> [ F fd ]) ~out:(fun _ -> []) fd.Tir.fn_name (fun () -> f fd)

(** Add [f ()]'s time to [spent] under [n]: for a fixpoint that visits a
    function in many rounds; [clocked_rows] then writes one row for each. *)
let clocked (spent : (string, float) Hashtbl.t) n f =
  if not on then f ()
  else begin
    let t0 = now () in
    let r = f () in
    Hashtbl.replace spent n (now () -. t0 +. Option.value ~default:0. (Hashtbl.find_opt spent n)); r
  end

let clocked_rows ~step spent fns (answer : string -> bool array option) =
  if on then List.iter (fun (fd : Tir.fn_def) ->
      let n = fd.Tir.fn_name in
      let dt = Option.value ~default:0. (Hashtbl.find_opt spent n) in
      fns_s := !fns_s +. dt;
      if not dig then log_time step n dt
      else begin
        let facts () = per_name fd (fun g -> if g = n then [] else
                                   match answer g with Some a -> [ modes (Some a) ] | None -> []) in
        if chain then ignore (key_of (F fd :: facts ()));
        let t0 = now () in
        let facts = facts () in
        if chain then sums := (!cur ^ "/" ^ step, n, "", "", names fd, []) :: !sums;
        row ~step ~fname:n ~dt (digests [ F fd ] facts) (digests [ modes (answer n) ] []);
        if cost then cost_add step (now () -. t0);
        self_s := !self_s +. (now () -. t0)
      end) fns

(** A whole pass: its wall time, and how much of it the rows above cover. *)
let pass (p : string) (f : unit -> 'a) : 'a =
  if not on then f ()
  else begin
    let saved = !cur in
    cur := p;
    let t0 = now () and s0 = !self_s and f0 = !fns_s in
    let r = f () in
    let total = now () -. t0 -. (!self_s -. s0) in
    Printf.bprintf rows "P\t%s\t%.2f\t%.2f\n" p (total *. 1e6) ((!fns_s -. f0) *. 1e6);
    cur := saved;
    r
  end

(** The facts [Fn_memo.map_fns]'s current caller reads per function. *)
let map_facts : (Tir.fn_def -> item list) ref = ref (fun _ -> [])
let with_map_facts f k =
  if not on then k ()
  else begin
    let saved = !map_facts in
    map_facts := f;
    Fun.protect ~finally:(fun () -> map_facts := saved) k
  end

(* Lowering's reads from the type map and the name tables, in order. *)
let trace : item list ref = ref []
let tracing = ref false
let note i = if !tracing then trace := i :: !trace

let flush () =
  if on then begin
    if chain then (let oc = open_out_bin (out_path ^ ".sum") in Marshal.to_channel oc !sums []; close_out oc);
    let oc = open_out_bin out_path in
    Buffer.output_buffer oc rows;
    List.iter (fun (c, st, f, dt) -> Printf.fprintf oc "F\t%s/%s\t%s\t%.2f\n" c st f (dt *. 1e6)) (List.rev !trows);
    Hashtbl.iter (fun k (t, n) -> Printf.fprintf oc "K\t%s\t%.2f\t%d\n" k (t *. 1e6) n) costs;
    Printf.fprintf oc "X\tself\t%.2f\n" (!self_s *. 1e6);
    close_out oc;
    exit 0   (* what follows is not measured *)
  end
