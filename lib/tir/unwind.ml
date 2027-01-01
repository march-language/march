(** Cleanup pads: which references each frame must release when a call in it
    is jumped over (specs/plans/2026-12-22-handler-unwind-plan.md).

    A handler killed while parked in [receive()], or a caught panic, leaves
    March frames by a jump, so nothing runs the releases that follow the call.
    This pass computes, per call, the references the frame still owes at that
    point; codegen ([Llvm_ctx.emit]) turns such a call into an [invoke] whose
    unwind edge performs the releases, and the runtime walks the frames with
    [_Unwind_ForcedUnwind] (march_unwind_jump, runtime/march_runtime.c).

    {1 Modes ([MARCH_UNWIND])}

    [stop], the default, puts pads on the calls that can reach [receive()]: a
    kill of a parked handler.  [all] adds every call that can panic, for caught
    panics and supervised crashes; it costs an actor program 10 to 20 percent
    of its own code and is opt-in.  [off] emits none.  Where a program needs no
    pad, {!plan} returns the module it was given and no table entry exists, so
    emission is unchanged.

    {1 The analysis}

    One backward walk per function over the FINAL TIR (after Drop, Escape and
    Opt), so no pass has to carry the answer.  [need] maps a variable to the
    releases every continuation performs on it: a release or an ownership
    transfer adds one, [inc_rc] removes one, a binder leaves scope at its
    binding, and paths join at the minimum.  It fails towards the leak we have
    today: a reference some path does not consume is not released. *)

module SM = Map.Make (String)
module SS = Set.Make (String)

type mode = Off | Stop | All

let mode : mode Lazy.t =
  lazy (match Sys.getenv_opt "MARCH_UNWIND" with
        | None | Some ("" | "stop") -> Stop
        | Some "all" -> All
        | Some ("0" | "off") -> Off
        | Some s ->
          Printf.eprintf "march: MARCH_UNWIND=%s: expected off, stop or all\n" s;
          exit 1)

(** Cleared by the driver for a target with no unwinder (WASM). *)
let supported = ref true

(** The CAS-key tag of a mode other than the default: it changes the emitted
    code. *)
let cas_tag () =
  match Lazy.force mode with
  | Stop -> None | Off -> Some "unwind=off" | All -> Some "unwind=all"

(* How the continuation gives a reference up, hence how a pad must. *)
type kind =
  | Deep      (** the whole value: ownership moved on, or a [__drop$T] *)
  | Shallow   (** the cell only: its fields already have other owners *)
  | Clo       (** the closure environment of an apply function *)

type use =
  | Any              (** null on this path: any number of releases is right *)
  | Ops of kind list

(* [None]: every continuation diverges. *)
type need = (Tir.var * use) SM.t option

(* ── The table codegen reads ─────────────────────────────────────────── *)

(* Keyed by the call node itself: [Hashtbl.hash] finds the bucket, physical
   equality the node.  Two equal calls in one function have different needs. *)
let table : (int, Tir.expr * Tir.expr list) Hashtbl.t = Hashtbl.create 64
let fns_with_pads : (string, unit) Hashtbl.t = Hashtbl.create 16
let active = ref false
(* How many entries of [table] were recorded for calls of each top-level
   function: [March_cas.Unit_key] finds a function's entries by walking its
   body, and checks that it found this many. *)
let recorded : (string, int) Hashtbl.t = Hashtbl.create 16

let reset () =
  Hashtbl.reset table; Hashtbl.reset fns_with_pads; Hashtbl.reset recorded; active := false

let recorded_for name = Option.value ~default:0 (Hashtbl.find_opt recorded name)

(** The releases to run if the call [e] is jumped over; [None] when [e] is not
    a call that can be. *)
let releases (e : Tir.expr) : Tir.expr list option =
  if not !active then None
  else
    List.find_map (fun (e', ops) -> if e' == e then Some ops else None)
      (Hashtbl.find_all table (Hashtbl.hash e))

let fn_has_pads name = !active && Hashtbl.mem fns_with_pads name

(* ── Which calls can be jumped over ──────────────────────────────────── *)

let atom_name = function Tir.AVar v -> Some v.Tir.v_name | _ -> None

let is_fn_atom = function
  | Tir.AVar { Tir.v_ty = Tir.TFn _; _ } -> true | _ -> false

(* Builtins that neither park nor panic.  Only [All] consults it, and a name
   missing here costs a pad, never a wrong release. *)
let quiet name =
  String.starts_with ~prefix:"__drop" name
  || List.mem name
    [ "march_decrc_freed"; "=="; "!="; "<"; ">"; "<="; ">="; "&&"; "||"; "not";
      "string_length"; "string_byte_length"; "string_concat"; "++";
      "+."; "-."; "*."; "/."; "int_to_string"; "bool_to_string"; "float_to_string" ]

(* Builtins that keep a function value and do not call it here. *)
let keeps_fn name =
  List.mem name [ "register_actor_inspect"; "spawn"; "signal_watch" ]
  || String.starts_with ~prefix:"task_spawn" name

(* Compiler-made release functions: nothing in them parks or panics. *)
let is_glue n =
  List.exists (fun prefix -> String.starts_with ~prefix n)
    [ "__drop"; Tir_names.update_fn_prefix; Tir_names.clo_drop_fn_prefix; Tir_names.actor_drop_fn_prefix ]

let rec iter_calls f (e : Tir.expr) =
  match e with
  | Tir.EApp _ | Tir.ECallPtr _ -> f e
  | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> iter_calls f a; iter_calls f b
  | Tir.ECase (_, brs, d) ->
    List.iter (fun (b : Tir.branch) -> iter_calls f b.Tir.br_body) brs;
    Option.iter (iter_calls f) d
  | _ -> ()

(* The function a call names, where it names one. *)
let called_name = function
  | Tir.EApp (v, _) | Tir.ECallPtr (Tir.AVar v, _) -> Some v.Tir.v_name
  | _ -> None

(* The functions of [fns] that hold a call that can be jumped over, and every
   function those reach by a direct call, in the order of [fns].  Only these
   can get a pad, and the walk of one reads the callee table only at the
   functions it calls, so the rest need no analysis at all. *)
let reaching_a_jump (jumps : Tir.expr -> bool) (fns : Tir.fn_def list) : Tir.fn_def list =
  let by_name = Hashtbl.create 1024 in
  List.iter (fun (f : Tir.fn_def) -> Hashtbl.replace by_name f.Tir.fn_name f) fns;
  let live = Hashtbl.create 256 in
  let rec mark (f : Tir.fn_def) =
    if not (Hashtbl.mem live f.Tir.fn_name) then begin
      Hashtbl.replace live f.Tir.fn_name ();
      iter_calls (fun e ->
          Option.iter mark (Option.bind (called_name e) (Hashtbl.find_opt by_name)))
        f.Tir.fn_body
    end in
  List.iter (fun (f : Tir.fn_def) ->
      let hit = ref false in
      iter_calls (fun e -> if not !hit && jumps e then hit := true) f.Tir.fn_body;
      if !hit then mark f) fns;
  List.filter (fun (f : Tir.fn_def) -> Hashtbl.mem live f.Tir.fn_name) fns

(* [jumps e]: the call node [e] can be jumped over.  A fixpoint over the
   module: a function does if a call in it does; a call through a closure does
   if any apply function in the program does. *)
let jumping_calls mode (m : Tir.tir_module) : Tir.expr -> bool =
  let fns = Hashtbl.create 256 in
  List.iter (fun (f : Tir.fn_def) -> Hashtbl.replace fns f.Tir.fn_name f) m.Tir.tm_fns;
  let set = Hashtbl.create 64 and clo = ref (mode = All) in
  let jumps (e : Tir.expr) =
    match e with
    | Tir.ECallPtr _ -> !clo
    | Tir.EApp (f, args) ->
      let n = f.Tir.v_name in
      if Hashtbl.mem fns n then Hashtbl.mem set n
      else (match mode with
          | Off -> false
          | All -> not (quiet n)
          | Stop -> n = "receive" || (!clo && not (keeps_fn n) && List.exists is_fn_atom args))
    | _ -> false in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun (f : Tir.fn_def) ->
        if not (Hashtbl.mem set f.Tir.fn_name || is_glue f.Tir.fn_name) then begin
          let hit = ref false in
          iter_calls (fun e -> if not !hit && jumps e then hit := true) f.Tir.fn_body;
          if !hit then begin
            if Sys.getenv_opt "MARCH_DEBUG_UNWIND" = Some "2" then
              iter_calls (fun e -> if jumps e then
                  Printf.eprintf "[unwind] %s: %s\n" f.Tir.fn_name (Pp.string_of_expr e)) f.Tir.fn_body;
            Hashtbl.replace set f.Tir.fn_name ();
            (* An actor's dispatch is a function value too, but only the
               runtime calls it. *)
            if f.Tir.fn_kind = Tir.FnApply then clo := true;
            changed := true
          end
        end) m.Tir.tm_fns
  done;
  jumps

(* Can a trap exist?  No actor, task or panic catcher: no pads. *)
let has_trap (m : Tir.tir_module) =
  let hit = ref false in
  List.iter (fun (f : Tir.fn_def) ->
      iter_calls (function
          | Tir.EApp (v, _) ->
            let n = v.Tir.v_name in
            if Tir_names.is_try_call n || n = "try_finally" || n = "spawn"
               || String.starts_with ~prefix:"task_spawn" n then hit := true
          | _ -> ()) f.Tir.fn_body) m.Tir.tm_fns;
  !hit

(* ── The backward walk ───────────────────────────────────────────────── *)

let diverging = Tir_verify_rc.diverging

(* What each function does with each parameter it owns: [Some k] when every
   path of its body releases it, as [k].  "Owned" in the borrow map only says
   who ought to release; a callee that leaks its parameter, or reads it
   through a builtin that never keeps it, must not count as releasing it.  The
   second case matters for safety: Escape gives such a callee a cell in the
   caller's FRAME ([Escape.never_kept_args]), and a pad there would free a
   stack address. *)
type callee_table = (string, kind option array) Hashtbl.t

type analysis = {
  k_table    : Kind.table;
  borrow_map : Borrow.borrow_map;
  penv       : Perceus_core.env;
  externs    : (string, unit) Hashtbl.t;
  callees    : callee_table;
  jumps      : Tir.expr -> bool;
}

let weaker x y = if x = y then x else Shallow

(* Only a call channel is released although it is linear: the runtime gives
   freeing one a meaning, "the call failed" (reply_ref_freed). *)
let is_reply_ty = function
  | Tir.TCon (("Reply" | "Actor.Reply"), _) -> true | _ -> false

(* Whether the arm [b] of a [case] on [scrut] takes over the scrutinee's
   fields, so that its own release of the scrutinee frees the cell only. *)
let arm_takes_over scrut (b : Tir.branch) =
  Case_handoff.strip_scrut_decrc scrut b.Tir.br_body <> None
  || Case_handoff.body_reuses_scrut scrut b.Tir.br_body
  || (match b.Tir.br_body with
      | Tir.ELet (_, Tir.EApp ({ Tir.v_name = "march_decrc_freed"; _ },
                               [ Tir.AVar y ]), _) -> y.Tir.v_name = scrut
      | _ -> false)

(* ── The forward walk ────────────────────────────────────────────────────

   What the frame HOLDS at each call: references counted per object, an object
   being a class of names ([let y = x] makes one of two).  The backward walk
   counts per name, which overstates: in

     state = { log = $l };  ...  let $t = $l in inc_rc $t; Cons(x, $l)

   it sees [$l] consumed at the end and not that [state] already took the one
   reference there was, and the [inc_rc] names an alias.  A pad that believed
   it freed [$l] under [state].  So a pad releases what BOTH walks grant: this
   one says the reference is the frame's, the other that the program itself
   would have released it (a callee that leaks, or a cell in a caller's frame,
   is held here and not needed there).

   In doubt this walk consumes: a callee with unknown modes takes all its
   arguments. *)

module IM = Map.Make (Int)

type held = {
  cls  : int SM.t;     (* name -> object *)
  held : int IM.t;     (* object -> references this frame holds *)
  envs : int list IM.t;
  (* A closure this frame allocated -> the objects its environment took a
     reference to, one entry per reference. *)
  freed : int list IM.t;
  (* The answer of [march_decrc_freed c] -> [c]'s entry of [envs]. *)
}

(* The atoms released by the run of releases that [e] starts with. *)
let rec leading_releases (e : Tir.expr) : Tir.atom list =
  match e with
  | Tir.ESeq (a, b) ->
    (match leading_releases a with [] -> [] | xs -> xs @ leading_releases b)
  | Tir.EDecRC a | Tir.EAtomicDecRC a -> [ a ]
  | Tir.EApp (f, [ a ]) when String.starts_with ~prefix:"__drop" f.Tir.v_name -> [ a ]
  | _ -> []

type value = Obj of int | Owned | Borrowed

let holdings (an : analysis) (fd : Tir.fn_def) (at : Tir.expr -> (string -> int * int) -> unit)
  : unit =
  let ctr = ref 0 in
  let count o st = Option.value ~default:0 (IM.find_opt o st.held) in
  let set o n st = { st with held = IM.add o n st.held } in
  let bind (v : Tir.var) value st =
    let name = v.Tir.v_name in
    match value with
    | Obj o -> { st with cls = SM.add name o st.cls }
    | Owned | Borrowed ->
      incr ctr;
      set !ctr (if value = Owned then 1 else 0)
        { st with cls = SM.add name !ctr st.cls } in
  let obj (a : Tir.atom) st = Option.bind (atom_name a) (fun n -> SM.find_opt n st.cls) in
  let change d a st = match obj a st with
    | Some o -> set o (max 0 (count o st + d)) st | None -> st in
  let take a st = change (-1) a st in
  let takes atoms st = List.fold_left (fun st a -> take a st) st atoms in
  let args_taken callee args =
    let known = Borrow.StringMap.mem callee an.borrow_map
                || not (Hashtbl.mem an.callees callee) in
    List.filteri (fun i _ -> not (known && Borrow.is_borrowed an.borrow_map callee i)) args in
  let objs atoms st = List.filter_map (fun a -> obj a st) atoms in
  (* What a [let] of [rhs] says about closure environments, [st] being the
     state before [rhs] and [o] the object it binds. *)
  let rec note_env (rhs : Tir.expr) st o st' =
    match rhs with
    (* [inc_rc r; alloc $Clo(.., r)]: a statement binds no name, so [st] still
       says which object each capture is. *)
    | Tir.ESeq (_, last) -> note_env last st o st'
    | Tir.EAlloc (Tir.TCon (n, _), xs) | Tir.EReuse (_, Tir.TCon (n, _), xs)
      when Tir_names.is_clo_struct n ->
      { st' with envs = IM.add o (objs xs st) st'.envs }
    | Tir.EApp ({ Tir.v_name = "march_decrc_freed"; _ }, [ c ]) ->
      (match Option.bind (obj c st) (fun c -> IM.find_opt c st.envs) with
       | Some captured -> { st' with freed = IM.add o captured st'.freed }
       | None -> st')
    | _ -> st' in
  (* [body] is the arm that runs when the environment died: the references it
     held are the frame's now.  The arm opens by releasing them
     ([Drop.rewrite_apply_clo_drop]), so without the credit those releases
     would be charged to the frame's own references.  Only what the arm does
     release there is credited: a capture nothing releases stays leaked. *)
  let credit_captures captured (body : Tir.expr) st =
    let rec remove1 o = function
      | [] -> None
      | x :: r when x = o -> Some r
      | x :: r -> Option.map (fun r -> x :: r) (remove1 o r) in
    fst (List.fold_left (fun (st, left) a ->
        match obj a st with
        | None -> (st, left)
        | Some o ->
          (match remove1 o left with
           | Some left -> (change 1 a st, left)
           | None -> (st, left))) (st, captured) (leading_releases body)) in
  let after_call e st =
    if an.jumps e then
      at e (fun name -> match SM.find_opt name st.cls with
          | Some o -> (o, count o st) | None -> (0, 0)) in
  (* [None]: the expression does not return. *)
  let rec go st (e : Tir.expr) : (held * value) option =
    match e with
    | Tir.ELet (v, rhs, body) ->
      Option.bind (go st rhs) (fun (st', value) ->
          let bound = bind v value { st' with cls = st.cls } in
          let bound = match SM.find_opt v.Tir.v_name bound.cls with
            | Some o -> note_env rhs st o bound | None -> bound in
          go bound body)
    | Tir.ESeq (a, b) ->
      Option.bind (go st a) (fun (st', _) -> go { st' with cls = st.cls } b)
    | Tir.EAtom a -> Some (st, match obj a st with Some o -> Obj o | None -> Borrowed)
    | Tir.EApp (f, args) ->
      let st = takes (args_taken f.Tir.v_name args) st in
      after_call e st;
      if List.mem f.Tir.v_name diverging then None else Some (st, Owned)
    | Tir.ECallPtr (Tir.AVar fv, args) when Hashtbl.mem an.externs fv.Tir.v_name ->
      let st = takes (args_taken fv.Tir.v_name args) st in
      after_call e st; Some (st, Owned)
    | Tir.ECallPtr (callee, args) ->
      let st = takes (callee :: args) st in
      after_call e st; Some (st, Owned)
    | Tir.EIncRC a | Tir.EAtomicIncRC a -> Some (change 1 a st, Borrowed)
    | Tir.EDecRC a | Tir.EAtomicDecRC a | Tir.EFree a -> Some (take a st, Borrowed)
    | Tir.ETuple xs | Tir.EAlloc (_, xs) -> Some (takes xs st, Owned)
    | Tir.EStackAlloc (_, xs) -> Some (takes xs st, Borrowed)
    | Tir.ERecord fs | Tir.EUpdate (_, fs) -> Some (takes (List.map snd fs) st, Owned)
    | Tir.EReuse (t, _, xs) -> Some (takes (t :: xs) st, Owned)
    | Tir.EAllocHole (t, _, xs, _) -> Some (takes (Option.to_list t @ xs) st, Owned)
    | Tir.ESetField (_, _, v) -> Some (take v st, Borrowed)
    | Tir.EField (Tir.AVar src, field)
      (* A handler moves its state out of the actor record.  Not its header:
         the runtime reads the dispatch closure of a dead actor. *)
      when Perceus_core.is_actor_move_source src
        && not (String.starts_with ~prefix:"$" field) -> Some (st, Owned)
    | Tir.EField _ -> Some (st, Borrowed)
    | Tir.ELetRec _ -> None
    | Tir.ECase (scrut, brs, default) ->
      let sv = match scrut with Tir.AVar v -> Some v | _ -> None in
      let shares = match sv with
        | Some v -> Perceus_core.scrutinee_shares_payload_storage an.penv v.Tir.v_ty
        | None -> false in
      let arm (b : Tir.branch) =
        let value = match sv, obj scrut st, b.Tir.br_vars with
          | Some _, Some o, [ _ ] when shares -> Obj o
          | Some x, _, _ when not shares && arm_takes_over x.Tir.v_name b -> Owned
          | _ -> Borrowed in
        let st = match Option.bind (obj scrut st) (fun o -> IM.find_opt o st.freed) with
          | Some captured when b.Tir.br_tag = "True" ->
            credit_captures captured b.Tir.br_body st
          | _ -> st in
        go (List.fold_left (fun st v -> bind v value st) st b.Tir.br_vars) b.Tir.br_body in
      let results = List.filter_map Fun.id
          (List.map arm brs @ (match default with Some d -> [ go st d ] | None -> [])) in
      match results with
      | [] -> None
      | (_, v0) :: rest ->
        let outer o = IM.mem o st.held in
        let same = match v0 with
          | Obj o -> outer o && List.for_all (fun (_, v) -> v = v0) rest
          | _ -> List.for_all (fun (_, v) -> v = v0) rest in
        let states, value =
          if same then (List.map fst results, v0)
          else
            (* Each arm hands its result over; one that hands over nothing of
               its own makes the join a borrow. *)
            let handed = List.map (fun (s, v) -> match v with
                | Obj o -> (set o (max 0 (count o s - 1)) s, count o s > 0)
                | Owned -> (s, true) | Borrowed -> (s, false)) results in
            (List.map fst handed, if List.for_all snd handed then Owned else Borrowed) in
        let held = IM.mapi (fun o _ ->
            List.fold_left (fun m s -> min m (count o s)) max_int states) st.held in
        Some ({ st with held }, value) in
  let n = List.length fd.Tir.fn_params in
  let has_modes = Borrow.StringMap.mem fd.Tir.fn_name an.borrow_map in
  let st0, _ = List.fold_left (fun (st, i) (p : Tir.var) ->
      let owned =
        p.Tir.v_name = Tir_names.clo_param_name
        || (has_modes && not (Borrow.is_borrowed an.borrow_map fd.Tir.fn_name i)
            && not (Tir_verify_rc.is_dps fd.Tir.fn_name && i = n - 1)) in
      (bind p (if owned then Owned else Borrowed) st, i + 1))
      ({ cls = SM.empty; held = IM.empty; envs = IM.empty; freed = IM.empty }, 0) fd.Tir.fn_params in
  ignore (go st0 fd.Tir.fn_body)

(** Walk [fd] backwards.  Returns what its body does with each parameter, and the calls
    that can be jumped over with what the frame owes at each. *)
let analyze_fn (an : analysis) (fd : Tir.fn_def)
  : kind option array * (Tir.expr * (Tir.var * kind) list) list =
  let tracked (v : Tir.var) =
    (v.Tir.v_lin = Tir.Unr || is_reply_ty v.Tir.v_ty)
    && (match v.Tir.v_ty with
        | Tir.TTuple [] | Tir.TUnit -> false
        (* The runtime owns the actor record; its handlers never do. *)
        | Tir.TCon (n, _) when Tir_names.is_actor_struct_name n -> false
        (* An entered frame's token: the saved stack holds the reference and
           march_cap_unwind pops it. *)
        | Tir.TCon ("CapAuthRef", _) -> false
        | _ -> true)
    && not (Perceus_core.is_actor_move_source v)
    && (v.Tir.v_name = Tir_names.clo_param_name || Kind.needs_rc_of an.k_table v.Tir.v_ty) in
  let find name (n : _ SM.t) =
    match SM.find_opt name n with Some (_, u) -> u | None -> Ops [] in
  let kinds name = function
    | None -> []
    | Some m -> (match find name m with Ops ks -> ks | Any -> []) in
  let add k (a : Tir.atom) (n : need) : need =
    match a, n with
    | Tir.AVar v, Some m when tracked v ->
      let k = if v.Tir.v_name = Tir_names.clo_param_name then Clo else k in
      (match find v.Tir.v_name m with
       | Any -> n
       | Ops ks -> Some (SM.add v.Tir.v_name (v, Ops (k :: ks)) m))
    | _ -> n in
  let adds k atoms n = List.fold_left (fun n a -> add k a n) n atoms in
  let inc (a : Tir.atom) (n : need) : need =
    match a, n with
    | Tir.AVar v, Some m ->
      (match find v.Tir.v_name m with
       | Any | Ops [] -> n
       | Ops ks ->
         (* Keep the most cautious release for what is left. *)
         let rec drop1 k = function
           | [] -> None
           | x :: r when x = k -> Some r
           | x :: r -> Option.map (fun r -> x :: r) (drop1 k r) in
         let ks = match drop1 Deep ks with
           | Some r -> r
           | None -> (match drop1 Clo ks with Some r -> r | None -> List.tl ks) in
         Some (SM.add v.Tir.v_name (v, Ops ks) m))
    | _ -> n in
  let remove name = Option.map (SM.remove name) in
  let join (a : need) (b : need) : need =
    match a, b with
    | None, n | n, None -> n
    | Some a, Some b ->
      let rec zip xs ys = match xs, ys with
        | x :: xs, y :: ys -> weaker x y :: zip xs ys | _ -> [] in
      Some (SM.merge (fun _ x y ->
          match x, y with
          | Some (v, Any), Some (_, u) | Some (_, u), Some (v, Any) -> Some (v, u)
          | Some (v, Ops xs), Some (_, Ops ys) ->
            (match zip xs ys with [] -> None | ks -> Some (v, Ops ks))
          (* Not mentioned: that path does not release it. *)
          | _ -> None) a b) in
  (* The arguments a call of [callee] takes over, and how it releases them. *)
  let taken callee args n =
    let last = List.length args - 1 in
    let modes = Hashtbl.find_opt an.callees callee in
    snd (List.fold_left (fun (i, n) a ->
        let k =
          (* [__drop$T(x)], and the depth-taking [__dropd$T(x, depth)]. *)
          if String.starts_with ~prefix:"__drop" callee then
            if i = 0 then Some Deep else None
          else if Tir_verify_rc.is_dps callee && i = last then None
          else match modes with
            | Some ks -> if i < Array.length ks then ks.(i) else None
            | None ->
              if callee = "cap_restore" || Borrow.is_borrowed an.borrow_map callee i
                 || (match a with
                     | Tir.AVar v -> Escape.never_kept callee i v.Tir.v_ty
                     | _ -> true)
              then None
              else if callee = "march_decrc_freed" then Some Shallow else Some Deep in
        (i + 1, match k with Some k -> add k a n | None -> n)) (0, n) args) in
  let notes = ref [] in
  let note scope (e : Tir.expr) (after : need) =
    if an.jumps e then
      notes := (e, match after with
        | None -> []
        | Some m ->
          SM.fold (fun name (v, u) acc ->
              match u with
              | Ops ks when SS.mem name scope -> List.map (fun k -> (v, k)) ks @ acc
              | _ -> acc) m []) :: !notes in
  (* Names whose cell lives in the frame: never released. *)
  let rec stack_result stack (e : Tir.expr) = match e with
    | Tir.EStackAlloc _ -> true
    | Tir.EAtom (Tir.AVar v) -> SS.mem v.Tir.v_name stack
    | Tir.ELet (_, _, b) | Tir.ESeq (_, b) -> stack_result stack b
    | Tir.ECase (_, brs, d) ->
      List.exists (fun (b : Tir.branch) -> stack_result stack b.Tir.br_body) brs
      || Option.fold ~none:false ~some:(stack_result stack) d
    | _ -> false in
  (* [scope]: the bound names a pad may release.  [res]: what the context does
     with [e]'s value. *)
  let rec go ~scope ~stack (e : Tir.expr) (after : need) (res : kind list) : need =
    match e with
    | Tir.ELet (v, rhs, body) ->
      let n = v.Tir.v_name in
      let on_stack = stack_result stack rhs in
      let scope' = if on_stack then SS.remove n scope else SS.add n scope in
      let stack' = if on_stack then SS.add n stack else SS.remove n stack in
      let a = go ~scope:scope' ~stack:stack' body after res in
      go ~scope ~stack rhs (remove n a) (kinds n a)
    | Tir.ESeq (a, b) ->
      go ~scope ~stack a (go ~scope ~stack b after res) []
    | Tir.ECase (scrut, brs, default) -> case ~scope ~stack scrut brs default after res
    | Tir.EAtom a -> List.fold_left (fun n k -> add k a n) after res
    | Tir.EApp (f, _) when List.mem f.Tir.v_name diverging ->
      note scope e after; None
    | Tir.EApp (f, args) ->
      note scope e after;
      taken f.Tir.v_name args after
    | Tir.ECallPtr (Tir.AVar fv, args) when Hashtbl.mem an.externs fv.Tir.v_name ->
      note scope e after;
      taken fv.Tir.v_name args after
    | Tir.ECallPtr (callee, args) ->
      note scope e after;
      let dps = match atom_name callee with
        | Some n -> Tir_verify_rc.is_dps n | None -> false in
      let last = List.length args - 1 in
      let args = List.filteri (fun i _ -> not (dps && i = last)) args in
      add Deep callee (adds Deep args after)
    | Tir.EIncRC a | Tir.EAtomicIncRC a -> inc a after
    | Tir.EDecRC a | Tir.EAtomicDecRC a | Tir.EFree a -> add Shallow a after
    | Tir.ETuple xs | Tir.EAlloc (_, xs) -> adds Deep xs after
    (* Who releases a frame cell's fields depends on what Escape deleted. *)
    | Tir.EStackAlloc _ -> after
    | Tir.ERecord fs | Tir.EUpdate (_, fs) -> adds Deep (List.map snd fs) after
    | Tir.EReuse (tok, _, xs) -> add Shallow tok (adds Deep xs after)
    | Tir.EAllocHole (tok, _, xs, _) ->
      let n = adds Deep xs after in
      Option.fold ~none:n ~some:(fun t -> add Shallow t n) tok
    | Tir.ESetField (_, _, v) -> add Deep v after
    | Tir.EField _ -> after
    | Tir.ELetRec _ -> None
  and case ~scope ~stack scrut brs default after res =
    let sv = match scrut with Tir.AVar v -> Some v | _ -> None in
    let shares = match sv with
      | Some v -> Perceus_core.scrutinee_shares_payload_storage an.penv v.Tir.v_ty
      | None -> false in
    let arm (b : Tir.branch) : need =
      let names = List.map (fun (v : Tir.var) -> v.Tir.v_name) b.Tir.br_vars in
      let scope = List.fold_left (fun s n -> SS.add n s) scope names in
      let stack = List.fold_left (fun s n -> SS.remove n s) stack names in
      let n = go ~scope ~stack b.Tir.br_body after res in
      let unbind n = List.fold_left (fun n x -> remove x n) n names in
      match sv, n with
      | None, _ | _, None -> unbind n
      | Some x, Some m ->
        let xn = x.Tir.v_name in
        if shares then begin
          match b.Tir.br_vars with
          | [ v ] when tracked v ->
            (* The payload is the scrutinee: one object. *)
            let ks = kinds v.Tir.v_name n in
            List.fold_left (fun n k -> add k (Tir.AVar x) n) (unbind n) ks
          | [] | [ _ ] when tracked x ->
            Option.map (SM.add xn (x, Any)) (unbind n)
          | _ -> unbind n
        end else begin
          (* The arm's own release of the cell pairs with the fields it took
             over.  Before the case the frame owns the value whole. *)
          let took_over = arm_takes_over xn b in
          let rec upgrade = function
            | Shallow :: r -> Deep :: r | k :: r -> k :: upgrade r | [] -> [] in
          let n = match find xn m with
            | Ops ks when took_over -> Some (SM.add xn (x, Ops (upgrade ks)) m)
            | _ -> n in
          unbind n
        end in
    let arms = List.map arm brs
               @ (match default with Some d -> [ go ~scope ~stack d after res ] | None -> []) in
    List.fold_left join None arms in
  let is_clo (p : Tir.var) = p.Tir.v_name = Tir_names.clo_param_name in
  let leased i (p : Tir.var) =
    not (is_clo p) && Borrow.is_borrowed an.borrow_map fd.Tir.fn_name i in
  let scope = List.fold_left (fun s (p : Tir.var) -> SS.add p.Tir.v_name s)
      SS.empty fd.Tir.fn_params in
  let entry = go ~scope ~stack:SS.empty fd.Tir.fn_body (Some SM.empty) [ Deep ] in
  let modes = Array.of_list (List.mapi (fun i (p : Tir.var) ->
      match kinds p.Tir.v_name entry with
      | [] -> None
      | _ when leased i p -> None
      | [ Clo ] -> Some Deep
      | [ k ] -> Some k
      (* More releases than the one reference a caller hands over. *)
      | _ -> None) fd.Tir.fn_params) in
  (modes, List.rev !notes)

(* Where the fixpoint starts: every owned parameter is released. *)
let assume_released (an : analysis) (fns : Tir.fn_def list) : unit =
  List.iter (fun (f : Tir.fn_def) ->
      let has_modes = Borrow.StringMap.mem f.Tir.fn_name an.borrow_map in
      Hashtbl.replace an.callees f.Tir.fn_name
        (Array.of_list (List.mapi (fun i (p : Tir.var) ->
             if p.Tir.v_name = Tir_names.clo_param_name then Some Deep
             (* A function a later pass created: its modes are unknown. *)
             else if not has_modes
                  || Borrow.is_borrowed an.borrow_map f.Tir.fn_name i then None
             else Some Deep) f.Tir.fn_params))) fns

let meet a b = match a, b with
  | Some x, Some y -> Some (weaker x y) | _ -> None

(* The fixpoint as first written: walk every function until a whole round
   changes nothing.  Only [MARCH_UNWIND_CHECK] runs it, to compare against
   {!settle_callees}. *)
let settle_plain (an : analysis) (fns : Tir.fn_def list) : unit =
  assume_released an fns;
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun (f : Tir.fn_def) ->
        let cur = Hashtbl.find an.callees f.Tir.fn_name in
        if Array.exists Option.is_some cur then begin
          let next = Array.map2 meet cur (fst (analyze_fn an f)) in
          if next <> cur then begin
            Hashtbl.replace an.callees f.Tir.fn_name next; changed := true
          end
        end) fns
  done

(* The greatest fixpoint: start from "every owned parameter is released" and
   weaken until each function's body agrees.  Returns, per function, the
   second half of [analyze_fn] against the settled table. *)
let settle_callees (an : analysis) (fns : Tir.fn_def list)
  : Tir.fn_def -> (Tir.expr * (Tir.var * kind) list) list =
  assume_released an fns;
  (* [analyze_fn] reads the table only at the functions [f] calls, so a
     function is walked again only after one of those entries changed.  The
     sweeps keep the order of the loop this replaces ("walk every function
     until nothing changes"), and a walk that is skipped would have returned
     what it returned last time, so the table comes out the same.  That loop
     cost forgepm 1.6 s of every compile. *)
  let callers : (string, string) Hashtbl.t = Hashtbl.create 1024 in
  List.iter (fun (f : Tir.fn_def) ->
      let seen = Hashtbl.create 16 in
      iter_calls (fun e ->
          match called_name e with
          | Some n when Hashtbl.mem an.callees n && not (Hashtbl.mem seen n) ->
            Hashtbl.replace seen n (); Hashtbl.add callers n f.Tir.fn_name
          | _ -> ()) f.Tir.fn_body) fns;
  let stale : (string, unit) Hashtbl.t = Hashtbl.create 1024 in
  List.iter (fun (f : Tir.fn_def) -> Hashtbl.replace stale f.Tir.fn_name ()) fns;
  let needs = Hashtbl.create 1024 in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun (f : Tir.fn_def) ->
        let name = f.Tir.fn_name in
        let cur = Hashtbl.find an.callees name in
        if Hashtbl.mem stale name && Array.exists Option.is_some cur then begin
          (* Before the walk: a function that calls itself goes stale again. *)
          Hashtbl.remove stale name;
          let modes, calls = analyze_fn an f in
          Hashtbl.replace needs name calls;
          let next = Array.map2 meet cur modes in
          if next <> cur then begin
            Hashtbl.replace an.callees name next; changed := true;
            List.iter (fun c -> Hashtbl.replace stale c ()) (Hashtbl.find_all callers name)
          end
        end) fns
  done;
  fun (f : Tir.fn_def) ->
    match Hashtbl.find_opt needs f.Tir.fn_name with
    | Some calls when not (Hashtbl.mem stale f.Tir.fn_name) -> calls
    | _ -> snd (analyze_fn an f)

(* [MARCH_UNWIND_CHECK=1]: settle every function of the module with the plain
   loop and require what {!plan} is about to use to be the same, function by
   function: the parameter modes, and each call with what the frame owes at
   it.  A function {!reaching_a_jump} dropped must have no such call. *)
let cross_check (an : analysis) ~(all : Tir.fn_def list) ~(kept : Tir.fn_def list)
    (needs_of : Tir.fn_def -> (Tir.expr * (Tir.var * kind) list) list) : unit =
  let plain = { an with callees = Hashtbl.create 256 } in
  settle_plain plain all;
  let is_kept = Hashtbl.create 64 in
  List.iter (fun (f : Tir.fn_def) -> Hashtbl.replace is_kept f.Tir.fn_name ()) kept;
  let bad = ref 0 in
  List.iter (fun (f : Tir.fn_def) ->
      let name = f.Tir.fn_name in
      let want = snd (analyze_fn plain f) in
      let got = if Hashtbl.mem is_kept name then needs_of f else [] in
      let same_calls =
        List.length want = List.length got
        && List.for_all2 (fun (e, owed) (e', owed') -> e == e' && owed = owed') want got in
      let same_modes =
        not (Hashtbl.mem is_kept name)
        || Hashtbl.find plain.callees name = Hashtbl.find an.callees name in
      if not (same_calls && same_modes) then begin
        incr bad; Printf.eprintf "[unwind-check] %s differs\n" name
      end) all;
  if !bad > 0 then begin
    Printf.eprintf "[unwind-check] FAILED: %d of %d functions differ from the plain loop\n%!"
      !bad (List.length all);
    exit 3
  end;
  Printf.eprintf "[unwind-check] ok: %d functions, %d kept\n%!"
    (List.length all) (List.length kept)

(** Fill the table for [m] and return [m] with the drop functions its pads
    need and nothing else called.  Identity when the mode is [Off]. *)
let plan ~(k_table : Kind.table) ~(borrow_map : Borrow.borrow_map)
    (m : Tir.tir_module) : Tir.tir_module =
  reset ();
  let mode = Lazy.force mode in
  if mode = Off || not !supported || not (has_trap m) then m
  else begin
    let jumps = jumping_calls mode m in
    let penv = { Perceus_core.empty_env with
                 Perceus_core.k_table; borrow_map; type_defs = m.Tir.tm_types;
                 collision_set = Kind.collision_set k_table } in
    let externs = Hashtbl.create 32 in
    List.iter (fun (ed : Tir.extern_decl) ->
        Hashtbl.replace externs ed.Tir.ed_march_name ()) m.Tir.tm_externs;
    let release, glue = Drop.releaser ~k_table m in
    let an = { k_table; borrow_map; penv; externs; jumps; callees = Hashtbl.create 256 } in
    let fns = List.filter (fun (f : Tir.fn_def) -> not (is_glue f.Tir.fn_name)) m.Tir.tm_fns in
    let all = fns in
    let fns = reaching_a_jump jumps all in
    let needs_of = settle_callees an fns in
    if Sys.getenv_opt "MARCH_UNWIND_CHECK" <> None then cross_check an ~all ~kept:fns needs_of;
    let pads = ref 0 in
    let record (fd : Tir.fn_def) (e, owed) =
      let ops = List.map (fun ((v : Tir.var), k) ->
          match k with
          | Deep -> release v
          | Shallow -> Tir.EDecRC (Tir.AVar v)
          (* Function-typed, so its release runs its captures' too. *)
          | Clo -> Tir.EDecRC (Tir.AVar { v with Tir.v_ty = Tir.TFn ([], Tir.TUnit) }))
          owed in
      Hashtbl.add table (Hashtbl.hash e) (e, ops);
      Hashtbl.replace recorded fd.Tir.fn_name (recorded_for fd.Tir.fn_name + 1);
      if ops <> [] then begin
        if Sys.getenv_opt "MARCH_DEBUG_UNWIND" = Some "2" then
          Printf.eprintf "[unwind] pad %s: %s owes %s\n" fd.Tir.fn_name
            (Pp.string_of_expr e)
            (String.concat ", " (List.map (fun ((v : Tir.var), k) ->
                 v.Tir.v_name ^ (match k with Deep -> "" | Shallow -> ":cell" | Clo -> ":env"))
                 owed));
        incr pads;
        Hashtbl.replace fns_with_pads fd.Tir.fn_name ()
      end in
    List.iter (fun fd ->
        let needs = needs_of fd in
        if List.exists (fun (_, owed) -> owed <> []) needs then
          holdings an fd (fun e held ->
              let owed = Option.value ~default:[]
                  (Option.map snd (List.find_opt (fun (e', _) -> e' == e) needs)) in
              (* What is needed of an object, up to what is held of it. *)
              let left = Hashtbl.create 8 in
              let grant ((v : Tir.var), _) =
                let o, n = held v.Tir.v_name in
                let n = Option.value ~default:n (Hashtbl.find_opt left o) in
                Hashtbl.replace left o (n - 1); n > 0 in
              record fd (e, List.filter grant owed))
        else List.iter (record fd) needs) fns;
    if !pads = 0 then begin reset (); m end
    else begin
      active := true;
      if Sys.getenv_opt "MARCH_DEBUG_UNWIND" <> None then
        Printf.eprintf "[unwind] %d pads in %d functions\n" !pads
          (Hashtbl.length fns_with_pads);
      { m with Tir.tm_fns = m.Tir.tm_fns @ glue () }
    end
  end
