(** Cleanup pads: which references each frame must release when a call in it
    is jumped over (specs/plans/2026-12-22-handler-unwind-plan.md).

    A handler killed while parked in [receive()], or a caught panic, leaves
    March frames by a jump, so nothing runs the releases that follow the call.
    This pass computes, per call, the references the frame still owes at that
    point; codegen ([Llvm_ctx.emit]) turns such a call into an [invoke] whose
    unwind edge performs the releases, and the runtime walks the frames with
    [_Unwind_ForcedUnwind] (march_unwind_jump, runtime/march_runtime.c).

    PROTOTYPE, off unless [MARCH_UNWIND=stop|all].  Off, {!plan} returns the
    module it was given and no table entry exists, so emission is unchanged.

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
        | Some "stop" -> Stop
        | Some "all" -> All
        | None | Some ("" | "0" | "off") -> Off
        | Some s ->
          Printf.eprintf "march: MARCH_UNWIND=%s: expected off, stop or all\n" s;
          exit 1)

(** Cleared by the driver for a target with no unwinder (WASM). *)
let supported = ref true

(** The CAS-key tag of the active mode: it changes the emitted code. *)
let cas_tag () =
  match Lazy.force mode with
  | Off -> None | Stop -> Some "unwind=stop" | All -> Some "unwind=all"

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

let reset () =
  Hashtbl.reset table; Hashtbl.reset fns_with_pads; active := false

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
    [ "__drop"; Tir_names.clo_drop_fn_prefix; Tir_names.actor_drop_fn_prefix ]

let rec iter_calls f (e : Tir.expr) =
  match e with
  | Tir.EApp _ | Tir.ECallPtr _ -> f e
  | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> iter_calls f a; iter_calls f b
  | Tir.ECase (_, brs, d) ->
    List.iter (fun (b : Tir.branch) -> iter_calls f b.Tir.br_body) brs;
    Option.iter (iter_calls f) d
  | _ -> ()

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

let analyze_fn ~(k_table : Kind.table) ~(borrow_map : Borrow.borrow_map)
    ~(penv : Perceus_core.env) ~(module_fns : (string, unit) Hashtbl.t)
    ~(externs : (string, unit) Hashtbl.t) ~(jumps : Tir.expr -> bool)
    ~(record : Tir.expr -> (Tir.var * kind) list -> unit) (fd : Tir.fn_def) =
  let tracked (v : Tir.var) =
    v.Tir.v_lin = Tir.Unr
    && (match v.Tir.v_ty with
        | Tir.TTuple [] | Tir.TUnit -> false
        (* The runtime owns the actor record; its handlers never do. *)
        | Tir.TCon (n, _) when Tir_names.is_actor_struct_name n -> false
        | _ -> true)
    && not (Perceus_core.is_actor_move_source v)
    && (v.Tir.v_name = Tir_names.clo_param_name || Kind.needs_rc_of k_table v.Tir.v_ty) in
  let find name (n : _ SM.t) =
    match SM.find_opt name n with Some (_, u) -> u | None -> Ops [] in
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
      let weaker x y = if x = y then x else Shallow in
      let rec zip xs ys = match xs, ys with
        | x :: xs, y :: ys -> weaker x y :: zip xs ys | _ -> [] in
      Some (SM.merge (fun _ x y ->
          match x, y with
          | Some (v, Any), Some (_, u) | Some (_, u), Some (v, Any) -> Some (v, u)
          | Some (v, Ops xs), Some (_, Ops ys) ->
            (match zip xs ys with [] -> None | ks -> Some (v, Ops ks))
          (* [Any] against "not mentioned": the other path does not release. *)
          | _ -> None) a b) in
  let consumed_args callee args =
    let known = Hashtbl.mem module_fns callee in
    let has_modes = Borrow.StringMap.mem callee borrow_map in
    let last = List.length args - 1 in
    List.filteri (fun i _ ->
        (* [__drop$T(x)], and the depth-taking [__dropd$T(x, depth)]. *)
        if String.starts_with ~prefix:"__drop" callee then i = 0
        else if i = 0 && Tir_names.is_apply_fn callee then true
        else if Tir_verify_rc.is_dps callee && i = last then false
        (* A function a later pass created: its modes are unknown. *)
        else if known && not has_modes then false
        else not (Borrow.is_borrowed borrow_map callee i)) args in
  (* Names whose cell lives in the frame: never released. *)
  let rec stack_result stack (e : Tir.expr) = match e with
    | Tir.EStackAlloc _ -> true
    | Tir.EAtom (Tir.AVar v) -> SS.mem v.Tir.v_name stack
    | Tir.ELet (_, _, b) | Tir.ESeq (_, b) -> stack_result stack b
    | Tir.ECase (_, brs, d) ->
      List.exists (fun (b : Tir.branch) -> stack_result stack b.Tir.br_body) brs
      || Option.fold ~none:false ~some:(stack_result stack) d
    | _ -> false in
  let note scope (e : Tir.expr) (after : need) =
    if jumps e then
      record e
        (match after with
         | None -> []
         | Some m ->
           SM.fold (fun name (v, u) acc ->
               match u with
               | Ops ks when SS.mem name scope -> List.map (fun k -> (v, k)) ks @ acc
               | _ -> acc) m []) in
  (* [scope]: the bound names a pad may release.  [res]: what the context
     does with [e]'s value. *)
  let rec go ~scope ~stack (e : Tir.expr) (after : need) (res : kind list) : need =
    match e with
    | Tir.ELet (v, rhs, body) ->
      let n = v.Tir.v_name in
      let on_stack = stack_result stack rhs in
      let scope' = if on_stack then SS.remove n scope else SS.add n scope in
      let stack' = if on_stack then SS.add n stack else SS.remove n stack in
      let a = go ~scope:scope' ~stack:stack' body after res in
      let vres = match a with
        | Some m -> (match find n m with Ops ks -> ks | Any -> [])
        | None -> [] in
      go ~scope ~stack rhs (remove n a) vres
    | Tir.ESeq (a, b) ->
      go ~scope ~stack a (go ~scope ~stack b after res) []
    | Tir.ECase (scrut, brs, default) -> case ~scope ~stack scrut brs default after res
    | Tir.EAtom a -> List.fold_left (fun n k -> add k a n) after res
    | Tir.EApp (f, _) when List.mem f.Tir.v_name diverging ->
      note scope e after; None
    | Tir.EApp (f, args) ->
      note scope e after;
      let k = if f.Tir.v_name = "march_decrc_freed" then Shallow else Deep in
      adds k (consumed_args f.Tir.v_name args) after
    | Tir.ECallPtr (Tir.AVar fv, args) when Hashtbl.mem externs fv.Tir.v_name ->
      note scope e after;
      adds Deep (consumed_args fv.Tir.v_name args) after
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
      | Some v -> Perceus_core.scrutinee_shares_payload_storage penv v.Tir.v_ty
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
            let ks = match find v.Tir.v_name m with Ops ks -> ks | Any -> [] in
            List.fold_left (fun n k -> add k (Tir.AVar x) n) (unbind n) ks
          | [] | [ _ ] when tracked x ->
            Option.map (SM.add xn (x, Any)) (unbind n)
          | _ -> unbind n
        end else begin
          (* The arm's own release of the cell pairs with the fields it took
             over.  Before the case the frame owns the value whole. *)
          let took_over =
            Case_handoff.strip_scrut_decrc xn b.Tir.br_body <> None
            || Case_handoff.body_reuses_scrut xn b.Tir.br_body
            || (match b.Tir.br_body with
                | Tir.ELet (_, Tir.EApp ({ Tir.v_name = "march_decrc_freed"; _ },
                                         [ Tir.AVar y ]), _) -> y.Tir.v_name = xn
                | _ -> false) in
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
  let scope = List.fold_left (fun (i, s) (p : Tir.var) ->
      let leased = Borrow.is_borrowed borrow_map fd.Tir.fn_name i
                   && p.Tir.v_name <> Tir_names.clo_param_name in
      (i + 1, if leased then s else SS.add p.Tir.v_name s)) (0, SS.empty) fd.Tir.fn_params
              |> snd in
  ignore (go ~scope ~stack:SS.empty fd.Tir.fn_body (Some SM.empty) [ Deep ])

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
    let module_fns = Hashtbl.create 256 and externs = Hashtbl.create 32 in
    List.iter (fun (f : Tir.fn_def) -> Hashtbl.replace module_fns f.Tir.fn_name ()) m.Tir.tm_fns;
    List.iter (fun (ed : Tir.extern_decl) ->
        Hashtbl.replace externs ed.Tir.ed_march_name ()) m.Tir.tm_externs;
    let release, glue = Drop.releaser ~k_table m in
    let pads = ref 0 in
    List.iter (fun (fd : Tir.fn_def) ->
        if not (is_glue fd.Tir.fn_name) then
          let record e owed =
            let ops = List.map (fun ((v : Tir.var), k) ->
                match k with
                | Deep -> release v
                | Shallow -> Tir.EDecRC (Tir.AVar v)
                (* Function-typed, so its release runs its captures' too. *)
                | Clo ->
                  Tir.EDecRC (Tir.AVar { v with Tir.v_ty = Tir.TFn ([], Tir.TUnit) }))
                owed in
            Hashtbl.add table (Hashtbl.hash e) (e, ops);
            if ops <> [] then begin
              incr pads;
              Hashtbl.replace fns_with_pads fd.Tir.fn_name ()
            end in
          analyze_fn ~k_table ~borrow_map ~penv ~module_fns ~externs ~jumps ~record fd)
      m.Tir.tm_fns;
    if !pads = 0 then begin reset (); m end
    else begin
      active := true;
      if Sys.getenv_opt "MARCH_DEBUG_UNWIND" <> None then
        Printf.eprintf "[unwind] %d pads in %d functions\n" !pads
          (Hashtbl.length fns_with_pads);
      { m with Tir.tm_fns = m.Tir.tm_fns @ glue () }
    end
  end
