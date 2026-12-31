(** A module's `let`s, read from its functions.

    A `let` of a module other than the entry is lowered to a function with no
    parameters ([Mod.x]), and a read of it is the bare variable [Mod.x].  This
    pass gives such a read the meaning a read of an entry `let` has
    ([Lower.lower_module] folds those into the functions that use them): one
    value per call of the function, however often it is read, shared with the
    `let`s that are computed from it.  Before, every read ran the initialiser
    again, so `let c = spawn(Counter)` was another actor at each use, and a
    `let` whose type has a variable left (`let e = Err("x")`: any [Ok] type)
    was never compiled, because Mono emits a generic function only for a call.

    What a function binds:
    - for a `let` of its own module, or of a module around it, the initialiser
      itself, with the `let`s that it reads bound once for both;
    - for another module's `let`, or a granted package's, a call of [Mod.x].
      That code is charged to the module that wrote it ([Cap_attrib]) and runs
      under its package's grant ([Auth_rt]), so it stays in its own function.

    The binding goes as deep as it can: in front of the smallest expression
    that holds every read, and never inside a nested function, whose body may
    run many times.  A branch that reads no `let` computes none.  A test or
    setup block runs once, so its `let`s come first, before anything it does,
    as they do in an entry.

    Left as they are: a literal, and a [String], which has one cell for the
    whole program ([Llvm_toplevel.memoized_module_let]), unless it is computed
    from a `let` bound here. *)

module SSet = Set.Make (String)
module SMap = Map.Make (String)

(** Rename the variables of [e]: [var] a use, [binder] a name [e] binds. *)
let map_vars ~(var : Tir.var -> Tir.var) ~(binder : Tir.var -> Tir.var)
    ~(fn_name : string -> string) (e : Tir.expr) : Tir.expr =
  let atom = function Tir.AVar v -> Tir.AVar (var v) | a -> a in
  let atoms = List.map atom in
  let fields = List.map (fun (k, a) -> (k, atom a)) in
  let rec go (e : Tir.expr) : Tir.expr =
    match e with
    | Tir.EAtom a -> Tir.EAtom (atom a)
    | Tir.EApp (f, args) -> Tir.EApp (var f, atoms args)
    | Tir.ECallPtr (f, args) -> Tir.ECallPtr (atom f, atoms args)
    | Tir.ELet (v, e1, e2) -> Tir.ELet (binder v, go e1, go e2)
    | Tir.ELetRec (fns, body) ->
      Tir.ELetRec (List.map (fun (f : Tir.fn_def) ->
          { f with Tir.fn_name = fn_name f.fn_name;
                   fn_params = List.map binder f.fn_params;
                   fn_body = go f.fn_body }) fns, go body)
    | Tir.ECase (a, brs, def) ->
      Tir.ECase (atom a, List.map (fun (b : Tir.branch) ->
          { b with Tir.br_vars = List.map binder b.br_vars; br_body = go b.br_body }) brs,
                 Option.map go def)
    | Tir.ETuple xs -> Tir.ETuple (atoms xs)
    | Tir.ERecord fs -> Tir.ERecord (fields fs)
    | Tir.EField (a, f) -> Tir.EField (atom a, f)
    | Tir.EUpdate (a, fs) -> Tir.EUpdate (atom a, fields fs)
    | Tir.EAlloc (t, xs) -> Tir.EAlloc (t, atoms xs)
    | Tir.EStackAlloc (t, xs) -> Tir.EStackAlloc (t, atoms xs)
    | Tir.ESeq (e1, e2) -> Tir.ESeq (go e1, go e2)
    (* RC, reuse and TRMC forms are inserted after lowering. *)
    | Tir.EFree _ | Tir.EIncRC _ | Tir.EDecRC _ | Tir.EAtomicIncRC _
    | Tir.EAtomicDecRC _ | Tir.EReuse _ | Tir.EAllocHole _ | Tir.ESetField _ -> e
  in
  go e

(** The names [e] reads or calls, at any depth. *)
let mentioned (e : Tir.expr) : SSet.t =
  let acc = ref SSet.empty in
  ignore (map_vars e ~binder:Fun.id ~fn_name:Fun.id
            ~var:(fun v -> acc := SSet.add v.Tir.v_name !acc; v));
  !acc

(** [e] with every name it binds renamed apart from the function it goes into
    (the [k]th initialiser put there). *)
let freshen (k : int) (e : Tir.expr) : Tir.expr =
  let bound : (string, string) Hashtbl.t = Hashtbl.create 16 in
  let add n =
    if not (Hashtbl.mem bound n) then Hashtbl.replace bound n (Printf.sprintf "%s$ml%d" n k) in
  let note v = add v.Tir.v_name; v in
  ignore (map_vars ~var:Fun.id ~binder:note ~fn_name:(fun n -> add n; n) e);
  let name n = Option.value ~default:n (Hashtbl.find_opt bound n) in
  let rename (v : Tir.var) = { v with Tir.v_name = name v.v_name } in
  map_vars ~var:rename ~binder:rename ~fn_name:(fun n ->
      let n' = name n in
      if Lower_state.is_module_init_lambda n then Lower_state.note_module_init_lambda n';
      n') e

type lets = {
  l_fns : (string, Tir.fn_def) Hashtbl.t;  (** the `let`s that are bound: name -> [Mod.x] *)
  l_reads : (string, SSet.t) Hashtbl.t;    (** those of them its initialiser reads *)
  l_order : (string, int) Hashtbl.t;       (** source order: a `let` after those it reads *)
}

let is_literal (fn : Tir.fn_def) = match fn.fn_body with Tir.EAtom (Tir.ALit _) -> true | _ -> false

(** The `let`s of the user's modules among [fns]. *)
let collect (fns : Tir.fn_def list) : lets =
  let all : (string, Tir.fn_def) Hashtbl.t = Hashtbl.create 16 in
  let l_order = Hashtbl.create 16 in
  List.iteri (fun i (fn : Tir.fn_def) ->
      if Lower_state.is_user_module_let fn.fn_name && not (is_literal fn) then begin
        Hashtbl.replace all fn.fn_name fn;
        Hashtbl.replace l_order fn.fn_name i
      end) fns;
  if Hashtbl.length all = 0 then { l_fns = all; l_reads = Hashtbl.create 1; l_order }
  else begin
    let refs = Hashtbl.create 16 in
    Hashtbl.iter (fun n (fn : Tir.fn_def) ->
        Hashtbl.replace refs n (SSet.filter (Hashtbl.mem all) (mentioned fn.fn_body))) all;
    (* A String that reads no bound `let` keeps its cell. *)
    let l_fns = Hashtbl.create 16 in
    Hashtbl.iter (fun n (fn : Tir.fn_def) ->
        if fn.fn_ret_ty <> Tir.TString then Hashtbl.replace l_fns n fn) all;
    let rec grow () =
      let more = Hashtbl.fold (fun n fn acc ->
          if Hashtbl.mem l_fns n || not (SSet.exists (Hashtbl.mem l_fns) (Hashtbl.find refs n))
          then acc else (n, fn) :: acc) all [] in
      if more <> [] then begin
        List.iter (fun (n, fn) -> Hashtbl.replace l_fns n fn) more; grow ()
      end in
    grow ();
    let l_reads = Hashtbl.create 16 in
    Hashtbl.iter (fun n _ ->
        Hashtbl.replace l_reads n (SSet.filter (Hashtbl.mem l_fns) (Hashtbl.find refs n))) l_fns;
    { l_fns; l_reads; l_order }
  end

(** [fn] with the `let`s it reads bound in it. *)
let bind_in (lets : lets) (fn : Tir.fn_def) : Tir.fn_def =
  let is_let n = Hashtbl.mem lets.l_fns n in
  if not (SSet.exists is_let (mentioned fn.fn_body)) then fn
  else begin
    let home = Lower_state.fn_module fn.fn_name in
    (* The initialiser may be put in [fn]: one module, and no grant. *)
    let own n =
      not (Hashtbl.mem Lower_state.fn_grant_tbl n)
      && (match home, Lower_state.name_module n with
          | Some h, Some m -> h = m || String.starts_with ~prefix:(m ^ ".") h
          | _ -> false) in
    let rec closure acc n =
      if SSet.mem n acc then acc
      else
        let acc = SSet.add n acc in
        if own n then SSet.fold (fun r acc -> closure acc r) (Hashtbl.find lets.l_reads n) acc
        else acc in
    let needed names = SSet.fold (fun n acc -> if is_let n then closure acc n else acc) names SSet.empty in
    let atom_needs atoms =
      needed (List.fold_left (fun s -> function
          | Tir.AVar v -> SSet.add v.Tir.v_name s | _ -> s) SSet.empty atoms) in
    let count = ref 0 in
    (* [bound]: the `let`s in scope, with the name each has here. *)
    let use bound (e : Tir.expr) : Tir.expr =
      let rec go e =
        match e with
        (* A call of a function-valued `let` is a call of the closure. *)
        | Tir.EApp (f, args) when SMap.mem f.Tir.v_name bound ->
          let ty = (Hashtbl.find lets.l_fns f.Tir.v_name).Tir.fn_ret_ty in
          (match map_vars ~var:rename ~binder:Fun.id ~fn_name:Fun.id (Tir.EApp (f, args)) with
           | Tir.EApp (f', args') -> Tir.ECallPtr (Tir.AVar { f' with Tir.v_ty = ty }, args')
           | e -> e)
        | Tir.ELet (v, e1, e2) -> Tir.ELet (v, go e1, go e2)
        | Tir.ESeq (e1, e2) -> Tir.ESeq (go e1, go e2)
        | Tir.ELetRec (fns, body) ->
          Tir.ELetRec (List.map (fun (f : Tir.fn_def) -> { f with Tir.fn_body = go f.fn_body }) fns, go body)
        | Tir.ECase (a, brs, def) ->
          let a = match a with Tir.AVar v -> Tir.AVar (rename v) | a -> a in
          Tir.ECase (a, List.map (fun (b : Tir.branch) -> { b with Tir.br_body = go b.br_body }) brs,
                     Option.map go def)
        | e -> map_vars ~var:rename ~binder:Fun.id ~fn_name:Fun.id e
      and rename (v : Tir.var) =
        match SMap.find_opt v.Tir.v_name bound with
        | Some n -> { v with Tir.v_name = n }
        | None -> v in
      go e in
    (* Bind [names] in front of what [k] makes of the new scope. *)
    let bind bound names (k : string SMap.t -> Tir.expr) : Tir.expr =
      let fresh = SSet.elements (SSet.filter (fun n -> not (SMap.mem n bound)) names) in
      let fresh = List.sort (fun a b ->
          compare (Hashtbl.find lets.l_order a) (Hashtbl.find lets.l_order b)) fresh in
      let rec go bound = function
        | [] -> k bound
        | n :: rest ->
          let let_fn = Hashtbl.find lets.l_fns n in
          incr count;
          let v = { Tir.v_name = Printf.sprintf "$mlet%d" !count; v_ty = let_fn.Tir.fn_ret_ty;
                    v_lin = Tir.Unr } in
          let rhs =
            if own n then begin
              Lower_state.note_module_init_binder v;
              use bound (freshen !count let_fn.Tir.fn_body)
            end else
              Tir.EApp ({ v with Tir.v_name = n; v_ty = Tir.TFn ([], let_fn.Tir.fn_ret_ty) }, []) in
          Tir.ELet (v, rhs, go (SMap.add n v.Tir.v_name bound) rest) in
      go bound fresh in
    let missing bound names = SSet.filter (fun n -> not (SMap.mem n bound)) names in
    let rec place bound (e : Tir.expr) : Tir.expr =
      let needs x = needed (mentioned x) in
      if SSet.is_empty (missing bound (needs e)) then use bound e
      else match e with
        | Tir.ELet (v, e1, e2) ->
          bind bound (SSet.inter (needs e1) (needs e2)) (fun b -> Tir.ELet (v, place b e1, place b e2))
        | Tir.ESeq (e1, e2) ->
          bind bound (SSet.inter (needs e1) (needs e2)) (fun b -> Tir.ESeq (place b e1, place b e2))
        | Tir.ECase (a, brs, def) ->
          bind bound (atom_needs [ a ]) (fun b ->
              let a = match use b (Tir.EAtom a) with Tir.EAtom a -> a | _ -> a in
              Tir.ECase (a, List.map (fun (br : Tir.branch) ->
                  { br with Tir.br_body = place b br.br_body }) brs, Option.map (place b) def))
        | Tir.ELetRec (fns, body) ->
          let inside = List.fold_left (fun s (f : Tir.fn_def) -> SSet.union s (needs f.fn_body))
              SSet.empty fns in
          bind bound inside (fun b ->
              Tir.ELetRec (List.map (fun (f : Tir.fn_def) ->
                  { f with Tir.fn_body = place b f.fn_body }) fns, place b body))
        | leaf -> bind bound (needs leaf) (fun b -> use b leaf) in
    let body =
      if Lower_state.is_run_once_fn fn.fn_name
      then bind SMap.empty (needed (mentioned fn.fn_body)) (fun b -> use b fn.fn_body)
      else place SMap.empty fn.fn_body in
    { fn with Tir.fn_body = body }
  end

let run (fns : Tir.fn_def list) : Tir.fn_def list =
  let lets = collect fns in
  if Hashtbl.length lets.l_fns = 0 then fns else List.map (bind_in lets) fns
