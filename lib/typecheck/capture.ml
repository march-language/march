(* Capture inference (ocap phase 8a,
   specs/2026-11-11-ocap-capture-checking-design.md; plan:
   specs/plans/2026-11-24-ocap-p8a-capture-sets-plan.md).

   A second pass over the already-typechecked program.  It reads each
   expression's solved type from [env.type_map], builds a parallel annotated
   type ([Capture_ty.t]) and emits inclusion constraints between set
   variables at every flow point; the least solution gives each function
   value an upper bound on what it can do when called.  It adds no
   diagnostic and nothing it computes is read by lowering.

   Two effect variables per function value keep narrowing sound (design
   §6.1): [own] collects the operations its body performs and the own reach
   of the named functions it calls directly, which the static authority at
   its creation site narrows; [valv] collects the sets of the function
   values it calls, which arrive whole.

   Where the pass does not model something the answer is
   [Capture_set.unknown], never a smaller set. *)

open Typecheck_types
open Typecheck_env
module S = March_caps.Capture_set
module T = Capture_ty

type svar = T.svar

(* MARCH_CAPTURE_DEBUG=1: every untracked spot, with its cause, on stderr. *)
let debug = Sys.getenv_opt "MARCH_CAPTURE_DEBUG" <> None

(* `--library` (forge passes it for a `type = "lib"` package): the files it
   holds true of are the package's own, and each public function there with
   a bare callback parameter draws [capture_bare_callback].  A library's
   callers find out about a bare callback only when their capturing closure
   is rejected at their own call, an error they cannot fix in the library;
   the warning moves it to the library's author.  [None]: off. *)
let lint_bare_callbacks : (string -> bool) option ref = ref None

(* ── the constraint store ───────────────────────────────────────────────── *)

type reason = { why : string; rspan : Ast.span }

type edge = {
  dst : svar;
  names : bool;  (** false: tracked names do not travel along it *)
  narrow : S.t option;  (** the source is narrowed by this before it flows *)
  ground_only : bool;  (** an instantiation's link back to its scheme *)
  written_in : bool;
      (** an instance's link back to an input position its public signature
          writes (see [finish_inst]): in the solve the body's checks read, only
          tracked names travel along it *)
  ewhy : reason option;
}

(* ── scoped handles (ocap phase 8b, design §7) ─────────────────────────────

   Each use of a function with a `scoped` callback parameter makes one tracked
   name and puts it in the set of the handle the callback receives.  The
   solver carries it wherever the handle flows.  An escape position is a set
   that must not hold a tracked name once everything is solved. *)

type route =
  | Returned  (** the callback's result *)
  | Table  (** written to a table *)
  | Message  (** sent to an actor *)
  | Actor  (** given to a spawned actor *)
  | Registry  (** kept by a builtin that runs or reads it later *)
  | Untracked  (** passed to code the pass cannot follow *)

(* What the value at an escape position is, for the message. *)
type shape = Itself | Function | Holder of string

type sink = {
  k_vars : svar list;
  k_route : route;
  k_at : Ast.span;
  k_what : string;  (** the builtin or the callee, when the message names one *)
  k_shape : shape;
  k_cond : svar option;  (** only when this set is of unknown origin *)
}

type scoped_use = {
  u_name : S.name;
  u_open : string;  (** the scoped function, as written *)
  u_at : Ast.span;
  u_cb : Ast.span option;  (** the callback argument, when the use is a call *)
  u_result : svar list;
  u_shape : shape;
  u_seeds : svar list;  (** where the name starts *)
}

(* An argument passed where a public signature wrote an explicit set
   (`f : a -> b needs IO.Console`): its set must be covered by it (design
   §8.1 rule 2; ocap phase 8c). *)
type bound = {
  b_vars : svar list;
  b_set : S.t;
  b_written : string;  (** the set as written *)
  b_at : Ast.span;
  b_callee : string;
  b_param : string;
  b_field : bool;  (** a declared type's field, not a function's parameter *)
  b_bare : bool;  (** a public signature's bare position: the set [()] (ocap phase 8c-2) *)
  b_sig : (string * int) option;  (** the callee's signature key and the parameter's index *)
  b_top : bool;  (** the parameter's own set, not one inside its type *)
  b_reach : bool;
      (** a variable written at the top of the parameter's type would bound
          it: its own set, or a bare position inside it ([top_reaches]) *)
  b_owner : string;  (** the function the value is passed from *)
  b_returned : bool;
      (** a parameter of the function value a public function returns: [b_at]
          is the call that returned it, [b_param] the written type's name *)
}

type store = {
  mutable next : int;
  mutable sinks : sink list;
  mutable bounds : bound list;
  mutable uses : scoped_use list;
  mutable next_name : int;
  effects : (svar, unit) Hashtbl.t;
      (** variables that stand for what running a function does, not for what
          a value holds: a tracked name never enters one (running a function
          that holds a handle does not make the caller hold it) *)
  consts : (svar, S.t) Hashtbl.t;
  const_why : (svar, (S.t * reason) list) Hashtbl.t;
  succ : (svar, edge list) Hashtbl.t;
  unknown_causes : (string, int) Hashtbl.t;
  mutable unknown_at : (string * Ast.span) list;
  mutable sig_calls : (string * string * T.t) list;
      (** each call of a function with a written signature: the callee, the
          caller and the call's result, so a result fix can follow the
          callee's result into the public functions that return it *)
}

let new_store () =
  { next = 0; sinks = []; bounds = []; uses = []; next_name = 0; effects = Hashtbl.create 256; consts = Hashtbl.create 1024; const_why = Hashtbl.create 256; succ = Hashtbl.create 1024;
    unknown_causes = Hashtbl.create 8; unknown_at = []; sig_calls = [] }

let add_const (st : store) ?why (v : svar) (c : S.t) : unit =
  if not (S.is_empty c) then begin
    let prior = Option.value ~default:S.empty (Hashtbl.find_opt st.consts v) in
    Hashtbl.replace st.consts v (S.union prior c);
    match why with
    | Some r ->
      Hashtbl.replace st.const_why v ((c, r) :: Option.value ~default:[] (Hashtbl.find_opt st.const_why v))
    | None -> ()
  end

let add_edge (st : store) ?narrow ?(ground_only = false) ?(written_in = false) ?(names = true) ?why (u : svar) (v : svar) : unit =
  if u <> v then begin
    let es = Option.value ~default:[] (Hashtbl.find_opt st.succ u) in
    if not
         (List.exists
            (fun e -> e.dst = v && e.narrow = narrow && e.ground_only = ground_only && e.written_in = written_in && e.names = names)
            es)
    then Hashtbl.replace st.succ u ({ dst = v; names; narrow; ground_only; written_in; ewhy = why } :: es)
  end

let add_unknown (st : store) (v : svar) ~(cause : string) (sp : Ast.span) : unit =
  Hashtbl.replace st.unknown_causes cause
    (1 + Option.value ~default:0 (Hashtbl.find_opt st.unknown_causes cause));
  st.unknown_at <- (cause, sp) :: st.unknown_at;
  if debug then
    Printf.eprintf "[capture] not tracked: %s at %s:%d:%d\n" cause sp.Ast.file sp.Ast.start_line sp.Ast.start_col;
  add_const st v S.unknown ~why:{ why = "not tracked: " ^ cause; rspan = sp }

(* The least solution reachable from [seeds], over plain and narrowing
   edges, and over the grounding edges too when [ground].  With [~body], what
   a caller passes to a position a public signature writes stays out of the
   callee's body: the solve the body's own checks read. *)
let solve ?(body = false) (st : store) ~(ground : bool) (seeds : svar list) : (svar, S.t) Hashtbl.t =
  let value : (svar, S.t) Hashtbl.t = Hashtbl.create 256 in
  let get v = Option.value ~default:S.empty (Hashtbl.find_opt value v) in
  let work = Queue.create () in
  List.iter
    (fun v ->
       match Hashtbl.find_opt st.consts v with
       | Some c when not (Hashtbl.mem value v) ->
         Hashtbl.replace value v c;
         Queue.add v work
       | _ -> ())
    seeds;
  while not (Queue.is_empty work) do
    let u = Queue.pop work in
    let cu = get u in
    List.iter
      (fun e ->
         if ground || not e.ground_only then begin
           let incoming = match e.narrow with Some by -> S.narrow cu ~by | None -> cu in
           let incoming = if body && e.written_in then S.only_names incoming else incoming in
           let incoming =
             if e.names && not (Hashtbl.mem st.effects e.dst) then incoming else S.without_names incoming
           in
           let old =
             match Hashtbl.find_opt value e.dst with
             | Some x -> x
             | None -> Option.value ~default:S.empty (Hashtbl.find_opt st.consts e.dst)
           in
           let merged = S.union old incoming in
           if (not (S.equal merged old)) || not (Hashtbl.mem value e.dst) then begin
             Hashtbl.replace value e.dst merged;
             Queue.add e.dst work
           end
         end)
      (Option.value ~default:[] (Hashtbl.find_opt st.succ u))
  done;
  value

(* ── schemes ────────────────────────────────────────────────────────────── *)

type active = {
  a_params : T.t list;
  a_result : T.t;
  a_result_ty : ty option;
  a_own : svar;
  a_val : svar;
  a_names : string list;  (** the parameters' names *)
  mutable a_kind_params : int list;
      (** parameters passed on as the KIND of an authority check: the
          function's reach has whatever kind its caller names there *)
}

type scheme = {
  sc_params : T.t list;
  sc_param_tys : ty option list;
  sc_result : T.t;
  sc_result_ty : ty option;
  sc_own : S.t;  (** the function's own reach, narrowed by its clause *)
  sc_kind_params : int list;  (** see [active.a_kind_params] *)
  sc_val : svar;
  sc_iface : svar list;
  sc_bounds : (svar * S.t) list;
  sc_flows : (svar * svar) list;
  sc_call_bounds : (svar * S.t) list;
  sc_call_flows : (svar * svar) list;
      (** what a caller sees: [sc_bounds] and [sc_flows] with each position
          the public signature writes taken as written (see [written_view]);
          the checks of the function's own body keep the inferred ones *)
  sc_written_in : (svar * S.t) list;
      (** each input position the public signature writes (a parameter's
          sets, and the parameters of a function value it returns), with the
          scopes written there: a caller's value is judged against it at the
          call, so it does not flow on into the body (see [finish_inst]) *)
}

type fstate = Done of scheme list | Active of active list * int  (** the depth of its group's root frame *)

type frame = {
  f_depth : int;
  mutable f_root : int;
  mutable f_vars : svar list;
  mutable f_members : (string * active list) list;
}

type site_kind = Lambda | Local_fn of string | Named_value of string

type raw_site = {
  rs_span : Ast.span;
  rs_key : Ast.span;
  rs_kind : site_kind;
  rs_owner : string;
  rs_set : svar;
  rs_ty : T.t;
}

type actor_info = { ac_handlers : string list; ac_init : Ast.expr; ac_init_params : string list }

type binding =
  | Bound of T.t * int  (** type, the lambda depth it was bound at *)
  | Full  (** an actor's state or a message field: whatever arrives, with any authority *)

type st = {
  env : env;
  d : T.decls;
  store : store;
  states : (string, fstate) Hashtbl.t;
  mutable frames : frame list;
  top : frame;
  hv : (int, svar) Hashtbl.t;
  known : (string, unit) Hashtbl.t;  (** every function key: recorded, referenced as a dispatch node, or with a body *)
  let_keys : (string, unit) Hashtbl.t;
  clauses : (string, S.t) Hashtbl.t;  (** a function's `needs` clause, scopes included *)
  extra_bodies : (string, (string list * Ast.expr) list) Hashtbl.t;
      (** bodies read from the declarations, for a checker entry point that
          records none (the editor's: [check_module_with_env]) *)
  actors : (string, actor_info) Hashtbl.t;
  handler_keys : (string, unit) Hashtbl.t;
  mod_uses : (string, string list) Hashtbl.t;  (** a module's `use`/`import` paths, by module prefix *)
  mod_aliases : (string, (string * string) list) Hashtbl.t;  (** a module's aliases: short name, long path *)
  mutable sites : raw_site list;
  annot : (Ast.span, T.t) Hashtbl.t;
  binders : (Ast.span, string * string) Hashtbl.t;  (** a `let` or pattern variable: its name, its owner *)
  fn_iface : (string, scheme list) Hashtbl.t;
  scoped : (string, int list) Hashtbl.t;
      (** functions with a `scoped` callback parameter: key to parameter indices *)
  sigs : (string, signature) Hashtbl.t;
      (** public functions' written signatures (ocap phase 8c) *)
  field_sets : (string, (string * (string * Ast.ty) list) list) Hashtbl.t;
      (** a constructor's or record type's fields, by bare name, as written:
          (field name or position, type) *)
  none_recorded : bool;
      (** the checker recorded no reach body for the program's own functions
          (the editor's and the REPL's entry point) *)
  unsound : [ `Drop_callee_effect | `Drop_arg_flow | `Narrow_values | `Escape ] option;
}

and signature = {
  g_name : Ast.name;  (** as declared *)
  g_home : string;  (** the module it is declared in, whose type names it writes *)
  g_params : (string * Ast.ty option) list;  (** the first clause's parameters *)
  g_ret : Ast.ty option;
  g_vars : string list;  (** the clause's capture variables *)
  g_pspans : Ast.span list;  (** each parameter's name, as written (the first clause's) *)
  g_params_span : Ast.span;  (** the parameter list, parentheses included *)
}

type ctx = {
  owner : string;
  act : active option;  (** the named function body being walked, when not inside a function value *)
  own : svar;
  valv : svar;
  scope : (string * binding) list;
  lams : (int * svar) list;  (** enclosing function values: (depth, set), innermost first *)
  depth : int;
  auth : S.t;
  at_module : bool;  (** walking a module-level binding's initialiser *)
  in_mock : bool;  (** inside a `mock` body (ocap phase 7; test builds only) *)
}

let fresh (s : st) : svar =
  let v = s.store.next in
  s.store.next <- v + 1;
  let f = match s.frames with f :: _ -> f | [] -> s.top in
  f.f_vars <- v :: f.f_vars;
  v

let hv_of (s : st) (id : int) : svar =
  match Hashtbl.find_opt s.hv id with
  | Some v -> v
  | None ->
    let v = fresh s in
    Hashtbl.replace s.hv id v;
    v

let gen (s : st) : T.gen = { T.fresh = (fun () -> fresh s); hv = hv_of s }
let of_ty (s : st) (ty : ty) : T.t = T.of_ty s.d (gen s) ty
let ty_at (s : st) (sp : Ast.span) : ty option = Hashtbl.find_opt s.env.type_map sp

let plain_at (s : st) (sp : Ast.span) : bool =
  match ty_at s sp with Some ty -> T.ty_is_plain s.d ty | None -> false

let of_span (s : st) (sp : Ast.span) : T.t =
  match ty_at s sp with
  | Some ty -> of_ty s ty
  | None ->
    if debug then
      Printf.eprintf "[capture] no recorded type at %s:%d:%d\n" sp.Ast.file sp.Ast.start_line sp.Ast.start_col;
    T.Opaque

(* ── flow: src ⊆ dst ────────────────────────────────────────────────────── *)

let rec flow (s : st) ?why (src : T.t) (dst : T.t) : unit =
  let st = s.store in
  let edge u v = add_edge st ?why u v in
  let cross a b = List.iter (fun u -> List.iter (fun v -> edge u v) (T.svars b)) (T.svars a) in
  match src, dst with
  | _, T.Plain | T.Plain, _ | _, T.Opaque -> ()
  | T.Opaque, d ->
    List.iter (fun v -> add_const st v S.unknown_origin) (T.svars d)
  | T.Hole { h_ty = Some t; _ }, d -> flow s ?why t d
  | T.Hole ({ h_ty = None; _ } as h), d -> h.h_out <- d :: h.h_out
  | a, T.Hole ({ h_ty = None; _ } as h) -> h.h_in <- a :: h.h_in
  | a, T.Hole { h_ty = Some t; _ } -> flow s ?why a t
  | T.Arrow (p1, r1, s1), T.Arrow (p2, r2, s2) ->
    edge s1 s2;
    flow s ?why p2 p1;
    flow s ?why r1 r2
  | T.Con (n1, a1, o1), T.Con (_, a2, o2) when List.length a1 = List.length a2 ->
    (match o1, o2 with Some u, Some v -> edge u v | _ -> ());
    let inv = T.variance s.d n1 = `Inv in
    List.iter2
      (fun x y ->
         flow s ?why x y;
         if inv then flow s ?why y x)
      a1 a2
  | T.Tuple a, T.Tuple b when List.length a = List.length b -> List.iter2 (flow s ?why) a b
  | T.Record a, T.Record b ->
    List.iter (fun (n, x) -> match List.assoc_opt n b with Some y -> flow s ?why x y | None -> ()) a
  | T.Var (_, h1), T.Var (_, h2) -> edge h1 h2
  | a, b ->
    if T.has_opaque a then List.iter (fun v -> add_const st v S.unknown_origin) (T.svars b);
    cross a b

let fill_hole (s : st) (h : T.hole) (t : T.t) : unit =
  h.h_ty <- Some t;
  let pending_in = h.h_in and pending_out = h.h_out in
  h.h_in <- [];
  h.h_out <- [];
  List.iter (fun a -> flow s a t) pending_in;
  List.iter (fun d -> flow s t d) pending_out

(* ── what the program declares ──────────────────────────────────────────── *)

let qual prefix n = if prefix = "" then n else prefix ^ "." ^ n

let add_field_set (s : st) (key : string) (ty : string) (fs : (string * Ast.ty) list) : unit =
  if List.exists (fun (_, t) -> Capture_ty.surface_has_needs t) fs then
    Hashtbl.replace s.field_sets key ((ty, fs) :: Option.value ~default:[] (Hashtbl.find_opt s.field_sets key))

(* The written fields of [key] for a value of type [n]: the entry of that
   type, or the only entry when the type is not known. *)
let field_set_for (s : st) (key : string) (n : string option) : (string * Ast.ty) list option =
  match Option.value ~default:[] (Hashtbl.find_opt s.field_sets key), n with
  | [], _ -> None
  | entries, Some n -> (
    let suffix a b = a = b || String.ends_with ~suffix:("." ^ a) b || String.ends_with ~suffix:("." ^ b) a in
    match List.filter (fun (ty, _) -> suffix ty n) entries with
    | [ (_, fs) ] -> Some fs
    | _ -> None)
  | [ (_, fs) ], None -> Some fs
  | _, None -> None

let scan_decls (s : st) (decls : Ast.decl list) : unit =
  let add_body key body =
    if not (Hashtbl.mem s.env.fn_row_bodies key) then
      Hashtbl.replace s.extra_bodies key (Option.value ~default:[] (Hashtbl.find_opt s.extra_bodies key) @ [ body ])
  in
  (* Only when the checker recorded no function body at all for the program
     (see the impl case below): otherwise the body is already there under
     the checker's own key, and walking it twice would report twice. *)
  let add_unrecorded key body = if s.none_recorded then add_body key body in
  let param_name = function
    | Ast.FPNamed p | Ast.FPDefault (p, _) -> p.Ast.param_name.Ast.txt
    | Ast.FPPat (Ast.PatVar n) -> n.Ast.txt
    | Ast.FPPat _ -> "_"
  in
  let rec go prefix (ds : Ast.decl list) =
    List.iter
      (fun (decl : Ast.decl) ->
         (match decl with
          | Ast.DUse (ud, _) ->
            let path = String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ud.Ast.use_path) in
            Hashtbl.replace s.mod_uses prefix (path :: Option.value ~default:[] (Hashtbl.find_opt s.mod_uses prefix))
          | Ast.DAlias (ad, _) ->
            let path = String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ad.Ast.alias_path) in
            Hashtbl.replace s.mod_aliases prefix
              ((ad.Ast.alias_name.Ast.txt, path) :: Option.value ~default:[] (Hashtbl.find_opt s.mod_aliases prefix))
          | _ -> ());
         (match decl with
          | Ast.DFn (def, _) ->
            (* A generated function (a protocol's step functions, derived
               impls, topology wiring, work-entry adapters) has no written
               signature to hold to the rules. Generators tag its name's span
               with a `<...>` file (`<none>`, `<control>`, `<work-entry>`,
               `<topology>`, ...), never a real path. *)
            let file = def.Ast.fn_name.Ast.span.Ast.file in
            (if def.Ast.fn_vis = Ast.Public && not (file <> "" && file.[0] = '<') then
               match def.Ast.fn_clauses with
               | cl :: _ ->
                 let params =
                   List.map
                     (function
                       | Ast.FPNamed p | Ast.FPDefault (p, _) -> (p.Ast.param_name.Ast.txt, p.Ast.param_ty)
                       | Ast.FPPat (Ast.PatVar n) -> (n.Ast.txt, None)
                       | Ast.FPPat _ -> ("_", None))
                     cl.Ast.fc_params
                 in
                 Hashtbl.replace s.sigs (qual prefix def.Ast.fn_name.Ast.txt)
                   { g_name = def.Ast.fn_name; g_home = prefix; g_params = params; g_ret = def.Ast.fn_ret_ty;
                     g_vars = Ast.needs_vars_of_attrs def.Ast.fn_attrs;
                     g_pspans =
                       List.map
                         (function
                           | Ast.FPNamed p | Ast.FPDefault (p, _) -> p.Ast.param_name.Ast.span
                           | Ast.FPPat (Ast.PatVar n) -> n.Ast.span
                           | Ast.FPPat _ -> Ast.dummy_span)
                         cl.Ast.fc_params;
                     g_params_span = cl.Ast.fc_params_span }
               | [] -> ());
            (match Ast.scoped_params_of_attrs def.Ast.fn_attrs with
             | [] -> ()
             | is -> Hashtbl.replace s.scoped (qual prefix def.Ast.fn_name.Ast.txt) is);
            List.iter
              (fun (cl : Ast.fn_clause) ->
                 add_body (qual prefix def.Ast.fn_name.Ast.txt) (List.map param_name cl.Ast.fc_params, cl.Ast.fc_body))
              def.Ast.fn_clauses
          | Ast.DLet (_, { Ast.bind_pat = Ast.PatVar n; bind_expr; _ }, _) ->
            add_body (qual prefix n.Ast.txt) ([], bind_expr)
          | Ast.DActor (_, n, a, _) ->
            List.iter
              (fun (h : Ast.actor_handler) ->
                 add_body
                   (qual prefix n.Ast.txt ^ "_" ^ h.Ast.ah_msg.Ast.txt)
                   (List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) h.Ast.ah_params, h.Ast.ah_body))
              (a.Ast.actor_handlers @ Option.to_list a.Ast.actor_on_stop)
          (* A test body or a setup block: a body of its own, so the
             function values made in it are sites. *)
          | Ast.DTest (t, sp) ->
            add_body (qual prefix (Printf.sprintf "$test@%d:%d" sp.Ast.start_line sp.Ast.start_col)) ([], t.Ast.test_body)
          | Ast.DSetup (e, sp) | Ast.DSetupAll (e, sp) ->
            add_body (qual prefix (Printf.sprintf "$setup@%d:%d" sp.Ast.start_line sp.Ast.start_col)) ([], e)
          | Ast.DDescribe (_, inner, _) -> go prefix inner
          (* An impl method and an interface default body.  Where the checker
             recorded reach bodies they are there under the impl's own key;
             a checker entry point that records none (the editor, the REPL)
             gets them here under a key of their own, so their bodies are
             walked and a scoped handle that leaves a callback in one is seen. *)
          | Ast.DImpl (impl, sp) ->
            if not (Typecheck_builtins.span_is_stdlib sp) then
              List.iter
                (fun ((m : Ast.name), (def : Ast.fn_def)) ->
                   List.iter
                     (fun (cl : Ast.fn_clause) ->
                        add_unrecorded
                          (qual prefix
                             (Printf.sprintf "$impl@%d:%d.%s" sp.Ast.start_line sp.Ast.start_col m.Ast.txt))
                          (List.map param_name cl.Ast.fc_params, cl.Ast.fc_body))
                     def.Ast.fn_clauses)
                impl.Ast.impl_methods
          | Ast.DInterface (iface, sp) ->
            if not (Typecheck_builtins.span_is_stdlib sp) then
              List.iter
                (fun (md : Ast.method_decl) ->
                   match md.Ast.md_default with
                   | Some body ->
                     add_unrecorded
                       (qual prefix
                          (Printf.sprintf "$default@%d:%d.%s" sp.Ast.start_line sp.Ast.start_col md.Ast.md_name.Ast.txt))
                       ([], body)
                   | None -> ())
                iface.Ast.iface_methods
          | _ -> ());
         match decl with
        | Ast.DMod (n, _, inner, _) -> go (qual prefix n.Ast.txt) inner
        | Ast.DType (_, tn, _, td, sp) when not (Typecheck_builtins.span_is_stdlib sp) -> (
          match td with
          (* Keyed by the bare constructor (or record type) name, with the
             qualified type each entry belongs to: two modules may each
             declare one. *)
          | Ast.TDVariant vs ->
            List.iter
              (fun (v : Ast.variant) ->
                 add_field_set s v.Ast.var_name.Ast.txt (qual prefix tn.Ast.txt)
                   (List.mapi (fun i t -> (string_of_int i, t)) v.Ast.var_args))
              vs
          | Ast.TDRecord fs ->
            add_field_set s tn.Ast.txt (qual prefix tn.Ast.txt)
              (List.map (fun (f : Ast.field) -> (f.Ast.fld_name.Ast.txt, f.Ast.fld_ty)) fs)
          | Ast.TDAlias _ -> ())
        | Ast.DLet (_, b, _) -> (
          match b.Ast.bind_pat with
          | Ast.PatVar n -> Hashtbl.replace s.let_keys (qual prefix n.Ast.txt) ()
          | _ -> ())
        | Ast.DFn ({ Ast.fn_needs = Some (entries, _); fn_name; _ }, _) ->
          Hashtbl.replace s.clauses (qual prefix fn_name.Ast.txt) (S.of_entries entries)
        | Ast.DActor (_, n, a, _) ->
          let q = qual prefix n.Ast.txt in
          let handlers =
            List.map (fun (h : Ast.actor_handler) -> q ^ "_" ^ h.Ast.ah_msg.Ast.txt)
              (a.Ast.actor_handlers @ Option.to_list a.Ast.actor_on_stop)
          in
          List.iter (fun k -> Hashtbl.replace s.handler_keys k ()) handlers;
          Hashtbl.replace s.actors q
            { ac_handlers = handlers; ac_init = a.Ast.actor_init;
              ac_init_params = List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) a.Ast.actor_init_params }
        | _ -> ())
      ds
  in
  go "" decls;
  Hashtbl.iter (fun k _ -> Hashtbl.replace s.known k ()) s.extra_bodies

(* A name as written in [owner], to the function it names.  The module's own
   functions first; then through an `alias` or a `use`/`import` of the
   module or of one that encloses it.  The program has typechecked, so a
   spelling that finds a function this way names that function. *)
let resolve (s : st) (owner : string) (name : string) : string option =
  match March_caps.Cap_rows.resolve_ref ~scopes:s.env.fn_scopes s.known owner name with
  | Some _ as r -> r
  | None ->
    let prefix =
      let p = March_caps.Cap_rows.ref_prefix ~scopes:s.env.fn_scopes owner in
      if p = "" then "" else String.sub p 0 (String.length p - 1)
    in
    let rec enclosing p =
      p :: (match String.rindex_opt p '.' with Some i -> enclosing (String.sub p 0 i) | None -> if p = "" then [] else [ "" ])
    in
    let mods = enclosing prefix in
    let known k = if Hashtbl.mem s.known k then Some k else None in
    let first f xs = List.fold_left (fun acc x -> match acc with Some _ -> acc | None -> f x) None xs in
    let via_alias =
      match String.index_opt name '.' with
      | None -> None
      | Some i ->
        let head = String.sub name 0 i and rest = String.sub name i (String.length name - i) in
        first
          (fun m ->
             match List.assoc_opt head (Option.value ~default:[] (Hashtbl.find_opt s.mod_aliases m)) with
             | Some long -> first known [ long ^ rest; qual m long ^ rest ]
             | None -> None)
          mods
    in
    (match via_alias with
     | Some _ as r -> r
     | None ->
       first
         (fun m ->
            first
              (fun path -> first known [ path ^ "." ^ name; qual m path ^ "." ^ name ])
              (Option.value ~default:[] (Hashtbl.find_opt s.mod_uses m)))
         mods)

let bodies_of (s : st) (key : string) : (string list * Ast.expr) list =
  match Hashtbl.find_opt s.env.fn_row_bodies key with
  | Some bodies -> bodies
  | None -> Option.value ~default:[] (Hashtbl.find_opt s.extra_bodies key)

let clause_of (s : st) (key : string) : S.t option =
  match Hashtbl.find_opt s.clauses key with
  | Some c -> Some c
  | None ->
  match Hashtbl.find_opt s.env.fn_bound_points key with
  | Some { fb_origin = Fn_decl; fb_caps; _ } ->
    Some (S.of_scopes (List.map (fun kind -> { S.kind; arg = None }) fb_caps))
  | _ -> None

(* The package grant of [owner]'s module, as static authority (design §14). *)
let grant_of (s : st) (owner : string) : S.t option =
  if Hashtbl.length s.env.grant_module_pkgs = 0 then None
  else
    let rec up (k : string) : string option =
      match Hashtbl.find_opt s.env.grant_module_pkgs k with
      | Some p -> Some p
      | None -> (
        match String.rindex_opt k '.' with
        | Some i -> up (String.sub k 0 i)
        | None -> if k = "" then None else Hashtbl.find_opt s.env.grant_module_pkgs "")
    in
    match up owner with
    | None -> None
    | Some pkg -> (
      match Hashtbl.find_opt s.env.fn_bound_points (pkg ^ "$grant") with
      | Some { fb_origin = Dep_grant { text; _ }; fb_caps; _ } -> (
        (* The grant as written, scopes included. *)
        match March_caps.Dep_grants.parse_scope_text text with
        | Ok entries -> Some (S.of_entries entries)
        | Error _ -> Some (S.of_scopes (List.map (fun kind -> { S.kind; arg = None }) fb_caps)))
      | Some { fb_caps; _ } -> Some (S.of_scopes (List.map (fun kind -> { S.kind; arg = None }) fb_caps))
      | None -> None)

(* ── literal targets (builder's call 4) ─────────────────────────────────── *)

let lit_string (e : Ast.expr) : (string * bool) option =
  match e with
  | Ast.ELit (Ast.LitString v, _) -> Some (v, false)
  | Ast.EApp (Ast.EVar op, [ Ast.ELit (Ast.LitString v, _); _ ], _) when op.Ast.txt = "++" -> Some (v, true)
  | _ -> None

(* The scoped element a call's literal target gives, if any: (kind, scope). *)
let literal_scope (env : Typecheck_env.env) (name : string) (args : Ast.expr list) : S.scope option =
  let arg i = Option.bind (List.nth_opt args i) lit_string in
  match Scoped_literal_check.url_arg env name with
  | Some i -> (
    match arg i with
    | Some (url, prefix) -> (
      match March_caps.Host_scope.authority_of_url ~prefix url with
      | Some a ->
        let default_port =
          (String.length url >= 8 && String.sub url 0 8 = "https://" && a.a_port = 443)
          || (String.length url >= 7 && String.sub url 0 7 = "http://" && a.a_port = 80)
        in
        let host = if default_port then a.a_host else Printf.sprintf "%s:%d" a.a_host a.a_port in
        let path =
          match March_caps.Host_scope.url_path_of_literal ~prefix url with
          | Some p when p <> "/" && March_caps.Host_scope.path_ok p -> p
          | _ -> ""
        in
        let text = host ^ path in
        (match March_caps.Host_scope.parse_decl (Some text) with
         | Ok _ -> Some { S.kind = "IO.NetConnect"; arg = Some text }
         | Error _ -> None)
      | None -> None)
    | None -> None)
  | None -> (
    (* The scans the module-scope checks use, on this call alone: every
       argument that is not a literal is blanked so a nested call's literal
       is not taken for this one's. *)
    let shallow =
      Ast.EApp
        ( Ast.EVar { Ast.txt = name; span = Ast.dummy_span },
          List.map (function Ast.ELit _ as l -> l | _ -> Ast.EHole (None, Ast.dummy_span)) args,
          Ast.dummy_span )
    in
    match Typecheck_caps.literal_path_uses [] shallow with
    | [ (builtin, p, _) ] -> (
      match List.assoc_opt builtin Typecheck_builtins.builtin_cap_table with
      | Some kind when p <> "" && not (String.contains p ';') -> Some { S.kind; arg = Some p }
      | _ -> None)
    | _ :: _ -> None
    | [] -> (
      match Typecheck_caps.name_uses [] shallow with
      | [ Typecheck_caps.NameLit (_, kind, n, _) ]
        when n <> "" && not (String.exists (fun c -> c = ';' || c = '=' || c = ',') n) ->
        Some { S.kind; arg = Some n }
      | _ -> None))

(* A callee's own reach with its kind-level element replaced by the scoped
   one a literal target gives. *)
let scope_own (own : S.t) (lit : S.scope option) : S.t =
  match lit with
  | None -> own
  | Some sc ->
    if S.is_unknown own then own
    else
      let rest, hit =
        List.partition (fun (x : S.scope) -> not (x.kind = sc.kind && x.arg = None)) (S.scopes own)
      in
      if hit = [] then own else S.of_scopes (sc :: rest)

(* Builtins whose result holds no function value from anywhere: one that
   never returns, or one that makes a fresh, empty container.  Every other
   builtin that returns a function-holding value no argument accounts for is
   treated as conjuring it (builder's call 8). *)
let fresh_result_builtins : string list =
  [ (* never return *)
    "panic_"; "unreachable_"; "todo_";
    (* empty containers and Vault slots whose contents are tracked through
       writes. Existing named tables are accounted for in [call_named]. *)
    "vault_new"; "vault_acquire_typed"; "ring_buf_make";
    (* a fresh handle: an ordinary handle holds nothing (design §4.4) *)
    "handle_new";
    (* a pid: holding one adds nothing to a set (design §2) *)
    "pid_of_int"; "actor_whereis";
    (* decoded or logged data: no function value can come out of it *)
    "from_json"; "elts"; "logger_get_fields"; "diag_context_get" ]

(* Builtins that run function values registered earlier, by other code: the
   caller can do whatever those can.  (The registration itself charges the
   registrant, as any builtin handed a function does.) *)
let dispatching_builtins : string list = [ "logger_dispatch" ]

(* ── schemes: generalise and instantiate ────────────────────────────────── *)

let dedup (l : svar list) : svar list = List.sort_uniq compare l

let rec resolve_holes (t : T.t) : T.t =
  match t with
  | T.Hole { h_ty = Some t'; _ } -> resolve_holes t'
  | T.Arrow (a, b, v) -> T.Arrow (resolve_holes a, resolve_holes b, v)
  | T.Con (n, args, so) -> T.Con (n, List.map resolve_holes args, so)
  | T.Tuple ts -> T.Tuple (List.map resolve_holes ts)
  | T.Record fs -> T.Record (List.map (fun (n, x) -> (n, resolve_holes x)) fs)
  | t -> t

(* A function value's type with its result hole replaced by what filled it;
   parameter holes are kept (an unused parameter stays a hole). *)
let rec resolve_holes_result (t : T.t) : T.t =
  match t with
  | T.Arrow (p, r, v) -> T.Arrow (p, resolve_holes_result r, v)
  | T.Hole { h_ty = Some t'; _ } -> t'
  | t -> t

let generalise (s : st) (key : string) (value : (svar, S.t) Hashtbl.t) (a : active) : scheme =
  let params = List.map resolve_holes a.a_params and result = resolve_holes a.a_result in
  let iface = dedup ((a.a_val :: List.concat_map T.svars params) @ T.svars result) in
  let get v =
    match Hashtbl.find_opt value v with
    | Some x -> x
    | None -> Option.value ~default:S.empty (Hashtbl.find_opt s.store.consts v)
  in
  let own = get a.a_own in
  let own = match clause_of s key with Some c -> S.narrow own ~by:c | None -> own in
  let is_iface = Hashtbl.create 16 in
  List.iter (fun v -> Hashtbl.replace is_iface v ()) iface;
  let flows =
    List.concat_map
      (fun u ->
         let seen = Hashtbl.create 32 in
         let out = ref [] in
         let rec dfs x =
           List.iter
             (fun e ->
                (* Not along a creation edge ([names] false): making a
                   function value runs nothing it holds.  What it holds from
                   outside its creator reaches the creator by the capture
                   edges, and a call of it by its own set, so only what the
                   creator was handed as a parameter stops here; following
                   the edge said a function runs a parameter that a local
                   helper only wrapped in a closure. *)
                if (not e.ground_only) && e.narrow = None && e.names && not (Hashtbl.mem seen e.dst) then begin
                  Hashtbl.replace seen e.dst ();
                  if Hashtbl.mem is_iface e.dst && e.dst <> u then out := (u, e.dst) :: !out;
                  dfs e.dst
                end)
             (Option.value ~default:[] (Hashtbl.find_opt s.store.succ x))
         in
         dfs u;
         !out)
      iface
  in
  let bounds = List.filter_map (fun v -> let c = get v in if S.is_empty c then None else Some (v, c)) iface in
  { sc_params = params;
    sc_param_tys = List.map (function T.Hole h -> h.T.h_hm | _ -> None) a.a_params;
    sc_result_ty = a.a_result_ty;
    sc_kind_params = List.sort_uniq compare a.a_kind_params;
    sc_result = result; sc_own = own; sc_val = a.a_val; sc_iface = iface;
    sc_bounds = bounds; sc_flows = flows; sc_call_bounds = bounds; sc_call_flows = flows;
    sc_written_in = [] }

type inst = {
  i_fresh : (svar, svar) Hashtbl.t;
  i_mapped : (int, T.t) Hashtbl.t;
}

let inst_var (s : st) (i : inst) (v : svar) : svar =
  match Hashtbl.find_opt i.i_fresh v with
  | Some v' -> v'
  | None ->
    let v' = fresh s in
    Hashtbl.replace i.i_fresh v v';
    v'

let rec refresh (s : st) (t : T.t) : T.t =
  match t with
  | T.Plain | T.Opaque | T.Var _ -> t
  | T.Arrow (a, b, _) -> T.Arrow (refresh s a, refresh s b, fresh s)
  | T.Con (n, args, so) -> T.Con (n, List.map (refresh s) args, Option.map (fun _ -> fresh s) so)
  | T.Tuple ts -> T.Tuple (List.map (refresh s) ts)
  | T.Record fs -> T.Record (List.map (fun (n, x) -> (n, refresh s x)) fs)
  | T.Hole { h_ty = Some t'; _ } -> refresh s t'
  | T.Hole { h_ty = None; _ } -> T.Opaque

let map_tvar (s : st) (i : inst) (id : int) (hv : svar) (t : T.t) : unit =
  if not (Hashtbl.mem i.i_mapped id) then begin
    Hashtbl.replace i.i_mapped id t;
    let hv' = inst_var s i hv in
    (* What a value of this type holds is in the variable's set (a
       function's parameters are not something it holds). *)
    List.iter (fun v -> add_edge s.store v hv') (T.held t);
    (* And out again: a value of this type that the function hands back
       holds whatever the function knows a value of this type can hold,
       which is how a function value conjured inside it (read from a table
       opened by name) reaches the caller as not tracked. *)
    List.iter (fun v -> add_edge s.store hv' v) (T.held t);
    if T.has_opaque t then add_const s.store hv' S.unknown_origin
  end

(* Bind the scheme's type variables from an argument's annotated type. *)
let rec bind_actual (s : st) (i : inst) (formal : T.t) (actual : T.t) : unit =
  match formal, actual with
  | T.Var (id, hv), a -> map_tvar s i id hv (refresh s a)
  | T.Hole { h_ty = Some f; _ }, a -> bind_actual s i f a
  | f, T.Hole { h_ty = Some a; _ } -> bind_actual s i f a
  | T.Arrow (p1, r1, _), T.Arrow (p2, r2, _) ->
    bind_actual s i p1 p2;
    bind_actual s i r1 r2
  | T.Con (_, a1, _), T.Con (_, a2, _) when List.length a1 = List.length a2 -> List.iter2 (bind_actual s i) a1 a2
  | T.Tuple a, T.Tuple b when List.length a = List.length b -> List.iter2 (bind_actual s i) a b
  | T.Record a, T.Record b ->
    List.iter (fun (n, x) -> match List.assoc_opt n b with Some y -> bind_actual s i x y | None -> ()) a
  | f, T.Plain ->
    (* A plain argument holds no set anywhere in it, so every type variable
       the formal mentions is plain at this call too.  Left unbound, [subst]
       would read such a variable as opaque, and an argument the callee
       mixes with it (a builtin may store one argument in another) would
       turn untracked: `Actor.call(pid, NextId, t)`, whose
       `Request(m, a)` argument is plain, made `pid` reach "any authority". *)
    let rec bind_plain (t : T.t) =
      match t with
      | T.Var (id, hv) -> map_tvar s i id hv T.Plain
      | T.Hole { h_ty = Some t'; _ } -> bind_plain t'
      | T.Con (_, args, _) | T.Tuple args -> List.iter bind_plain args
      | T.Record fs -> List.iter (fun (_, x) -> bind_plain x) fs
      | T.Plain | T.Opaque | T.Arrow _ | T.Hole { h_ty = None; _ } -> ()
    in
    bind_plain f
  | _ -> ()

(* The instance of a scheme type; [hm] is the solved type at that position
   when it is known, used for a type variable no argument bound. *)
let rec subst (s : st) (i : inst) (formal : T.t) (hm : ty option) : T.t =
  let sub_hm f = Option.bind hm (fun ty -> f (repr ty)) in
  match formal with
  | T.Plain | T.Opaque -> formal
  | T.Hole { h_ty = Some t; _ } -> subst s i t hm
  | T.Hole { h_ty = None; _ } -> T.new_hole ()
  | T.Var (id, hv) -> (
    match Hashtbl.find_opt i.i_mapped id with
    | Some t -> t
    | None ->
      let t = match hm with Some ty -> of_ty s ty | None -> T.Opaque in
      map_tvar s i id hv t;
      t)
  | T.Arrow (a, b, v) ->
    let ha = sub_hm (function TArrow (x, _) -> Some x | _ -> None) in
    let hb = sub_hm (function TArrow (_, y) -> Some y | _ -> None) in
    T.Arrow (subst s i a ha, subst s i b hb, inst_var s i v)
  | T.Con (n, args, so) ->
    let hs = sub_hm (function TCon (_, xs) when List.length xs = List.length args -> Some xs | _ -> None) in
    T.Con
      ( n,
        List.mapi (fun k a -> subst s i a (Option.map (fun xs -> List.nth xs k) hs)) args,
        Option.map (inst_var s i) so )
  | T.Tuple ts ->
    let hs = sub_hm (function TTuple xs when List.length xs = List.length ts -> Some xs | _ -> None) in
    T.Tuple (List.mapi (fun k a -> subst s i a (Option.map (fun xs -> List.nth xs k) hs)) ts)
  | T.Record fs ->
    let hs = sub_hm (function TRecord xs -> Some xs | _ -> None) in
    T.Record (List.map (fun (n, a) -> (n, subst s i a (Option.bind hs (List.assoc_opt n)))) fs)

(* Copy the scheme's bounds and flows onto the instance's variables, and
   link each instance variable back to the scheme's for grounding. *)
let finish_inst (s : st) (i : inst) (sc : scheme) ~(why : reason) : unit =
  List.iter (fun v -> ignore (inst_var s i v)) sc.sc_iface;
  Hashtbl.replace s.store.effects (inst_var s i sc.sc_val) ();
  List.iter (fun (v, c) -> add_const s.store ~why (inst_var s i v) c) sc.sc_call_bounds;
  List.iter (fun (u, v) -> add_edge s.store (inst_var s i u) (inst_var s i v)) sc.sc_call_flows;
  (* An input position the public signature writes is held to the written set
     at the call (rule 2), and the body is checked once against that set (its
     own written scopes seed it, see [state_of]); what a caller passes there
     must not reach the body's own checks, or a dependency's body would get
     errors that depend on how an app uses it.  It still reaches the sets the
     pass reports for the body's function values (those say what they can do
     at run time), and tracked handle names still travel either way, so a
     handle that escapes through the body is still found. *)
  Hashtbl.iter
    (fun v v' ->
       let written_in = List.mem_assoc v sc.sc_written_in in
       add_edge s.store ~ground_only:true ~written_in v' v)
    i.i_fresh

(* ── scoped handles: names and escape positions ─────────────────────────── *)

let rec shape_of (s : st) (t : T.t) : shape =
  match t with
  | T.Hole { h_ty = Some t'; _ } -> shape_of s t'
  | T.Arrow _ -> Function
  | T.Con (n, [], Some _) when T.is_handle n -> Itself
  | T.Con (n, _, _) -> Holder (T.bare n)
  | _ -> Holder ""

(* What a value holds, for an escape position: unlike [T.held], a function's
   parameters do not count and neither does its result, but the function's own
   set does (it captured the handle). *)
let add_sink (s : st) ?(what = "") ?cond (route : route) (sp : Ast.span) (ts : T.t list) : unit =
  if s.unsound <> Some `Escape then
    List.iter
      (fun t ->
         match T.held t with
         | [] -> ()
         | vars ->
           s.store.sinks <-
             { k_vars = vars; k_route = route; k_at = sp; k_what = what; k_shape = shape_of s t; k_cond = cond }
             :: s.store.sinks)
      ts

(* A use of the function [key], whose instantiated parameter types are
   [params]: one tracked name per `scoped` callback parameter. *)
let mark_scoped (s : st) ~(key : string) ~(written : string) ~(sp : Ast.span) ~(label : int -> string)
    ?(cb : int -> Ast.span option = fun _ -> None) (params : T.t list) : unit =
  match Hashtbl.find_opt s.scoped key with
  | None -> ()
  | Some idxs when s.unsound <> Some `Escape ->
    List.iter
      (fun k ->
         match Option.map resolve_holes (List.nth_opt params k) with
         | Some (T.Arrow (p, r, _)) ->
           let seeds = T.held p in
           if seeds <> [] then begin
             s.store.next_name <- s.store.next_name + 1;
             let name = { S.label = label k; id = s.store.next_name } in
             List.iter
               (fun v ->
                  add_const s.store v (S.of_name name)
                    ~why:{ why = Printf.sprintf "is the handle `%s` hands its callback" written; rspan = sp })
               seeds;
             s.store.uses <-
               { u_name = name; u_open = written; u_at = sp; u_cb = cb k; u_result = T.svars r; u_shape = shape_of s r;
                 u_seeds = seeds }
               :: s.store.uses
           end
         | _ -> ())
      idxs
  | Some _ -> ()

(* ── written signatures (ocap phase 8c) ─────────────────────────────────── *)

let rec strip_written (w : Ast.ty) : Ast.ty =
  match w with
  | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyRefine (t, _, _) -> strip_written t
  | t -> t

(* The set written at the end of a chain of arrows.  `a -> b -> c needs S`
   parses as `a -> (b -> c needs S)`, and March writes a two-argument
   function's type that way: the set covers every arrow of the chain (ocap
   phase 8c-2), since the pass gives a two-argument lambda's set to the outer
   arrow and no spelling could reach it otherwise. *)
let rec spine_set (w : Ast.ty) : Ast.needs_elem list option =
  match strip_written w with
  | Ast.TyArrow (_, r) ->
    (match strip_written r with
     | Ast.TyNeeds (inner, es) when (match strip_written inner with Ast.TyArrow _ -> true | _ -> false) -> Some es
     | Ast.TyArrow _ -> spine_set r
     | _ -> None)
  | _ -> None

(* The set written on a type's own value, when one is. *)
let written_top (w : Ast.ty) : Ast.needs_elem list option =
  match strip_written w with Ast.TyNeeds (_, es) -> Some es | _ -> spine_set w

let written_scopes (es : Ast.needs_elem list) : S.t =
  (* `needs IO`: any authority, an untracked reach included *)
  if List.exists (function Ast.NeedsScope ([ n ], None) -> n.Ast.txt = "IO" | _ -> false) es then S.unknown
  else
  S.of_scopes
    (List.filter_map
       (function
         | Ast.NeedsScope (path, arg) ->
           Some { S.kind = String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) path); arg }
         | Ast.NeedsVar _ -> None)
       es)

let written_vars (es : Ast.needs_elem list) : string list =
  List.filter_map (function Ast.NeedsVar n -> Some n.Ast.txt | Ast.NeedsScope _ -> None) es

(* The declared record types, and the module whose source writes the names
   looked up among them. *)
type records = { r_decls : (string list * (string * Ast.ty) list) StrMap.t; r_home : string }

let records_of (s : st) (g : signature) : records = { r_decls = s.env.records; r_home = g.g_home }

let enclosing (m : string) : string = match String.rindex_opt m '.' with Some i -> String.sub m 0 i | None -> ""

(* The declaration of the record type written [n], given [arity] arguments,
   whose value has the fields [names], with the records as that declaration
   sees them.  A record value's type is structural, so its fields' types are
   read from here.  Two modules may each declare one bare name: the nearest
   module around the one that writes it wins, then the one declaration that
   fits, and several that differ are not guessed among. *)
let record_declaration (recs : records) (n : string) ~(arity : int) (names : string list) :
    (records * string list * (string * Ast.ty) list) option =
  let want = List.sort compare names in
  let fits (params, fields) = List.length params = arity && List.sort compare (List.map fst fields) = want in
  let found k (params, fields) = Some ({ recs with r_home = enclosing k }, params, fields) in
  let rec around home =
    let k = qual home n in
    match StrMap.find_opt k recs.r_decls with
    | Some d when fits d -> found k d
    | _ -> if home = "" then None else around (enclosing home)
  in
  match around recs.r_home with
  | Some _ as d -> d
  | None ->
    let shown (params, fields) = (params, List.map (fun (f, w) -> (f, Ast.show_ty w)) fields) in
    let same k d acc = if T.bare k = T.bare n && fits d then (k, d) :: acc else acc in
    (match StrMap.fold same recs.r_decls [] with
     | (k, d) :: rest when List.for_all (fun (_, d') -> shown d' = shown d) rest -> found k d
     | _ -> None)

(* Each set a written type holds, with the set that bounds it: the one
   written on it, or else the nearest one written above it ([above]; the
   value it sits in), or [None] for a bare position.

   [subst] is given inside a record type's declaration, and maps its type
   parameters to the positions of the arguments written for them.  A bare
   arrow there captures what the record captures ([above]), and a field that
   writes a set keeps it (design §4.2).  [~declared:false] leaves out what a
   call has nothing to check in: those fields, which building the record
   checked ([record_bounds]), and what a field's function is given, which the
   callee supplies. *)
let rec written_positions (recs : records) ?(declared = true) ?subst ?above (w : Ast.ty) (t : T.t) :
    (svar * Ast.needs_elem list option) list =
  let t = match t with T.Hole { h_ty = Some t'; _ } -> t' | t -> t in
  (* A type variable's set is parametric (what the caller's type carries),
     not a set written or bounded here. *)
  let top_of t = match t with T.Arrow (_, _, v) | T.Con (_, _, Some v) -> [ v ] | _ -> [] in
  match strip_written w with
  (* written as a type variable: whatever the caller's type holds, at any
     instance (a `List(a)` parameter given a list of closures) *)
  | Ast.TyVar n ->
    (match Option.bind subst (List.assoc_opt n.Ast.txt) with Some positions -> positions t | None -> [])
  | w when Option.is_some subst && (not declared) && written_top w <> None -> []
  | Ast.TyNeeds (inner, es) ->
    List.map (fun v -> (v, Some es)) (top_of t) @ written_below recs ~declared ?subst ~above:es inner t
  | w ->
    let own = match spine_set w with Some es -> Some es | None -> above in
    List.map (fun v -> (v, own)) (top_of t) @ written_below recs ~declared ?subst ?above:own w t

and written_below (recs : records) ?(declared = true) ?subst ?above (w : Ast.ty) (t : T.t) :
    (svar * Ast.needs_elem list option) list =
  let t = match t with T.Hole { h_ty = Some t'; _ } -> t' | t -> t in
  let positions w t = written_positions recs ~declared ?subst ?above w t in
  match strip_written w, t with
  | Ast.TyNeeds (inner, _), _ -> written_below recs ~declared ?subst ?above inner t
  (* What the function returns sits in it; what it is given does not.  In a
     declared field every bare arrow is the record's, that one included, as
     every arrow of a constructor's field shares the value's set. *)
  | Ast.TyArrow (a, b), T.Arrow (pa, pb, _) ->
    (if Option.is_none subst then written_positions recs ~declared a pa
     else if declared then positions a pa
     else [])
    @ positions b pb
  | Ast.TyCon (_, ws), T.Con (_, ts, _) when List.length ws = List.length ts -> List.concat (List.map2 positions ws ts)
  | Ast.TyTuple ws, T.Tuple ts when List.length ws = List.length ts -> List.concat (List.map2 positions ws ts)
  | Ast.TyRecord ws, T.Record fs ->
    List.concat_map
      (fun ((n : Ast.name), w) -> match List.assoc_opt n.Ast.txt fs with Some t -> positions w t | None -> [])
      ws
  | Ast.TyCon (n, ws), T.Record fs ->
    (match record_declaration recs n.Ast.txt ~arity:(List.length ws) (List.map fst fs) with
     | Some (there, params, fields) ->
       let subst = List.map2 (fun p w -> (p, positions w)) params ws in
       List.concat_map
         (fun (f, w) ->
            match List.assoc_opt f fs with
            | Some t -> written_positions there ~declared ~subst ?above w t
            | None -> [])
         fields
     (* Which declaration it is cannot be told: all it holds sits in it. *)
     | None -> List.map (fun v -> (v, above)) (T.held t))
  | _ -> []

(* Each set of scopes alone written in [w], with the variables of [t] (the
   value put there) it bounds: the value's own sets for one written at the
   top, the matching position's below it (rule 2).  A set with a variable
   bounds nothing. *)
(* The sets of a type's type variables. *)
let rec tvar_sets (t : T.t) : svar list =
  match t with
  | T.Var (_, v) -> [ v ]
  | T.Arrow (a, b, _) -> tvar_sets a @ tvar_sets b
  | T.Con (_, args, _) | T.Tuple args -> List.concat_map tvar_sets args
  | T.Record fs -> List.concat_map (fun (_, x) -> tvar_sets x) fs
  | T.Hole { h_ty = Some t; _ } -> tvar_sets t
  | T.Plain | T.Opaque | T.Hole { h_ty = None; _ } -> []

(* Each set in [t] with whether it is an output of the function ([true]:
   what the function hands out, at [pos]) or an input (what it is given):
   a function's parameter flips the side. *)
let rec polarities ~(pos : bool) (t : T.t) : (svar * bool) list =
  match t with
  | T.Plain | T.Opaque | T.Hole { h_ty = None; _ } -> []
  | T.Hole { h_ty = Some t; _ } -> polarities ~pos t
  | T.Arrow (a, b, v) -> ((v, pos) :: polarities ~pos:(not pos) a) @ polarities ~pos b
  | T.Con (_, args, so) -> List.map (fun v -> (v, pos)) (Option.to_list so) @ List.concat_map (polarities ~pos) args
  | T.Tuple ts -> List.concat_map (polarities ~pos) ts
  | T.Record fs -> List.concat_map (fun (_, x) -> polarities ~pos x) fs
  | T.Var (_, v) -> [ (v, pos) ]

(* With [~public], a bare position is the set [()] (a public signature,
   design §5): each bound says whether it came from one, and whether it is the
   value's own set. *)
let scope_bounds (recs : records) ?(public = false) (w : Ast.ty) (t : T.t) : (svar list * Ast.needs_elem list * bool * bool) list =
  let t' = match t with T.Hole { h_ty = Some x; _ } -> x | x -> x in
  let own =
    match strip_written w, t' with
    | _, (T.Arrow (_, _, v) | T.Con (_, _, Some v)) -> [ v ]
    (* a declared record has no set of its own: it is what its fields hand out *)
    | Ast.TyCon _, T.Record _ -> List.filter_map (fun (v, out) -> if out then Some v else None) (polarities ~pos:true t')
    | _ -> []
  in
  let top =
    match written_top w with
    | Some es when written_vars es = [] -> [ (T.held t, es, false, true) ]
    | _ -> []
  in
  let positions = written_positions recs ~declared:false w t in
  (* A declared record's fields are one value to the reader: one bound. *)
  let whole, positions =
    match t' with
    | T.Record _ when public -> List.partition (fun (v, e) -> e = None && List.mem v own) positions
    | _ -> ([], positions)
  in
  top
  @ (if whole = [] then [] else [ (List.sort_uniq compare (List.map fst whole), [], true, true) ])
  @ List.filter_map
      (fun (v, e) ->
         match e with
         | Some es when written_vars es = [] -> Some ([ v ], es, false, List.mem v own)
         | None when public -> Some ([ v ], [], true, List.mem v own)
         | _ -> None)
      positions

(* The sets of [t] that a capture variable written at the top of the bare
   written type [w] bounds: its own set and every bare position inside it the
   variable reaches (a nested bare position takes the set written above it,
   ocap phase 8c-2), as an arrow inside a type argument does in
   `fs : List(Int -> Int) needs c`, but not what an arrow is given. *)
let covered_by_top (recs : records) (w : Ast.ty) (t : T.t) : svar list =
  let c = { Ast.txt = "c"; span = Ast.dummy_span } in
  List.filter_map
    (fun (v, e) -> match e with Some [ Ast.NeedsVar n ] when n == c (* this very name, not one written in [w] *) -> Some v | _ -> None)
    (written_positions recs (Ast.TyNeeds (w, [ Ast.NeedsVar c ])) t)

(* Whether the parameter fix, a variable at the top of [w], bounds [vs]. *)
let top_reaches (recs : records) (w : Ast.ty) (t : T.t) (vs : svar list) : bool =
  written_top w = None && vs <> [] && (let pos = covered_by_top recs w t in List.for_all (fun v -> List.mem v pos) vs)

(* The parameters of the function value a written result type describes,
   each with the instance type at that position: [: (A -> B -> C needs S)]
   gives [A] and [B]. *)
let rec returned_params (w : Ast.ty) (t : T.t) : (Ast.ty * T.t) list =
  let t = match t with T.Hole { h_ty = Some t'; _ } -> t' | t -> t in
  match strip_written w, t with
  | Ast.TyNeeds (inner, _), _ -> returned_params inner t
  | Ast.TyArrow (a, b), T.Arrow (pa, pb, _) -> (a, pa) :: returned_params b pb
  | _ -> []

(* What callers of a public function see (ocap phase 8c, after 8c-2): each
   set at a position its signature writes is the set written there, not the
   one inferred from the body.  An output's bounds are its written scopes and
   it receives exactly the inputs that share one of its written variables;
   the function's value (what running it runs) receives the inputs whose
   variables its clause lists.  Unwritten parameters and results, and type
   variables, keep the inferred scheme, and so does every flow out of them.
   The checks bound the inferred scheme by this one, so a caller only ever
   sees more than the body does, and a body edit that stays inside the
   signature cannot change a caller's verdict. *)
let written_view (recs : records) (g : signature) (sc : scheme) : scheme =
  if List.length g.g_params <> List.length sc.sc_params then sc
  else begin
    let tbl : (svar, Ast.needs_elem list * bool) Hashtbl.t = Hashtbl.create 16 in
    let note ~pos w t =
      let pol = polarities ~pos t in
      List.iter
        (fun (v, e) ->
           match List.assoc_opt v pol with
           | Some out when not (Hashtbl.mem tbl v) -> Hashtbl.replace tbl v (Option.value ~default:[] e, out)
           | _ -> ())
        (written_positions recs w t)
    in
    List.iteri
      (fun k p -> match List.nth_opt g.g_params k with Some (_, Some w) -> note ~pos:false w p | _ -> ())
      sc.sc_params;
    (match g.g_ret with Some w -> note ~pos:true w sc.sc_result | None -> ());
    if Hashtbl.length tbl = 0 && g.g_vars = [] then sc
    else begin
      let written v = Hashtbl.mem tbl v || v = sc.sc_val in
      let vars_of v =
        if v = sc.sc_val then g.g_vars
        else match Hashtbl.find_opt tbl v with Some (es, true) -> written_vars es | _ -> []
      in
      let inputs = Hashtbl.fold (fun v (es, out) acc -> if out then acc else (v, written_vars es) :: acc) tbl [] in
      let outputs = sc.sc_val :: Hashtbl.fold (fun v (_, out) acc -> if out then v :: acc else acc) tbl [] in
      let added =
        List.concat_map
          (fun o ->
             let want = vars_of o in
             List.filter_map
               (fun (u, xs) -> if u <> o && List.exists (fun x -> List.mem x want) xs then Some (u, o) else None)
               inputs)
          outputs
      in
      let kept = List.filter (fun (u, v) -> not (written v && Hashtbl.mem tbl u)) sc.sc_flows in
      let bounds =
        List.filter (fun (v, _) -> not (Hashtbl.mem tbl v)) sc.sc_bounds
        @ Hashtbl.fold
            (fun v (es, out) acc ->
               let c = written_scopes es in
               if out && not (S.is_empty c) then (v, c) :: acc else acc)
            tbl []
      in
      let written_in = Hashtbl.fold (fun v (es, out) acc -> if out then acc else (v, written_scopes es) :: acc) tbl [] in
      { sc with sc_call_bounds = bounds; sc_call_flows = List.sort_uniq compare (kept @ added);
        sc_written_in = List.sort compare written_in }
    end
  end

(* A field whose declaration writes a set of scopes alone bounds what is
   put in it (design §8.1 rule 2). *)
(* The declared record type a record literal or update builds: by its
   recorded type's name, or else the one declaration whose fields are
   exactly the literal's (a record literal's type is structural). *)
let record_decl (s : st) (ty : ty option) (names : string list) : (string * (string * Ast.ty) list) option =
  let by_name =
    match Option.map repr ty with
    | Some (TCon (tn, _)) -> Option.map (fun fs -> (tn, fs)) (field_set_for s (T.bare tn) (Some tn))
    | _ -> None
  in
  match by_name with
  | Some _ -> by_name
  | None ->
    let want = List.sort_uniq compare names in
    let hits =
      Hashtbl.fold
        (fun _ entries acc ->
           List.filter
             (fun (_, fs) ->
                List.for_all (fun (n, _) -> not (String.length n > 0 && n.[0] >= '0' && n.[0] <= '9')) fs
                && List.for_all (fun n -> List.mem_assoc n fs) want)
             entries
           @ acc)
        s.field_sets []
    in
    (match hits with [ h ] -> Some h | _ -> None)

let rec field_bound (s : st) ~(owner : string) ~(field : string) (written : Ast.ty) (t : T.t) (at : Ast.span) : unit =
  List.iter
    (fun (vs, es, _, top) ->
       s.store.bounds <-
         { b_vars = vs; b_set = written_scopes es; b_written = Ast.show_needs es; b_at = at;
           b_callee = owner; b_param = field; b_field = true; b_bare = false; b_sig = None; b_top = top;
           b_reach = false; b_owner = ""; b_returned = false }
         :: s.store.bounds)
    (scope_bounds { r_decls = s.env.records; r_home = "" } written t)

and record_bounds (s : st) (ty : ty option) (fields : (Ast.name * Ast.expr) list) (fts : (string * T.t) list) : unit =
  match record_decl s ty (List.map fst fts) with
  | Some (tn, fs) ->
    List.iter2
      (fun ((n : Ast.name), ex) (_, t) ->
         match List.assoc_opt n.Ast.txt fs with
         | Some w -> field_bound s ~owner:(T.bare tn) ~field:("field `" ^ n.Ast.txt ^ "`") w t (span_of_expr ex)
         | None -> ())
      fields fts
  | None -> ()

(* Builtins that keep an argument after they return (design §7.1). *)
let retaining_builtin (name : string) : (route * bool) option =
  (* the route, and whether the message names the builtin *)
  if List.mem name [ "send"; "send_checked"; "actor_send_after"; "actor_cast"; "actor_call"; "actor_call_untyped" ] then Some (Message, false)
  else if String.length name > 6 && String.sub name 0 6 = "vault_" then Some (Table, false)
  else if
    List.mem name
      [ "signal_watch"; "diag_observe"; "delivery_failed_watch"; "logger_add_field"; "logger_add_context";
        "mock_register"; "own"; "register_resource" ]
  then Some (Registry, true)
  else None

(* Builtins that call a function they are handed before they return and do
   not keep it.  Any other builtin handed a function value keeps it (a
   registration, a server's handler): the safe reading of a builtin nobody
   has listed. *)
let runs_now_builtin (name : string) : bool =
  let has_prefix p = String.length name >= String.length p && String.sub name 0 (String.length p) = p in
  List.mem name [ "try_finally"; "__try_call"; "__try_call_val"; "list_stable_sort_by"; "list_sort_by_int_key" ]
  || has_prefix "typed_array_" || has_prefix "native_"

(* A task holds the function it runs, and the task is the builtin's result:
   the name travels with the task value. *)
let task_builtin (name : string) : bool =
  String.length name >= 10 && String.sub name 0 10 = "task_spawn"

(* ── the walk ───────────────────────────────────────────────────────────── *)

let record_annot (s : st) (sp : Ast.span) (t : T.t) : unit =
  match t with T.Plain -> () | _ -> Hashtbl.replace s.annot sp t

let rec pat_binders (p : Ast.pattern) : Ast.name list =
  match p with
  | Ast.PatVar n -> [ n ]
  | Ast.PatWild _ | Ast.PatLit _ -> []
  | Ast.PatCon (_, ps) -> List.concat_map pat_binders ps
  | Ast.PatTuple (ps, _) | Ast.PatOr (ps, _) | Ast.PatAtom (_, ps, _) -> List.concat_map pat_binders ps
  | Ast.PatRecord (fs, _) -> List.concat_map (fun (_, p) -> pat_binders p) fs
  | Ast.PatAs (p, n, _) -> n :: pat_binders p

let ctor_fields (s : st) (ctor : string) (t : T.t) : T.t list option =
  match t with
  | T.Con (n, args, own) -> (
    let cis = Option.value ~default:[] (StrMap.find_opt ctor s.env.ctors) in
    (* The constructor of THIS type: two modules may each declare a type of
       one bare name with a constructor of one name.  A candidate is exact
       when its module-qualified type name agrees with the value's; with no
       exact one, a single candidate is taken and several are not guessed
       among. *)
    let suffix a b = a = b || String.ends_with ~suffix:("." ^ a) b in
    let full (ci : ctor_info) = if ci.ci_module = "" then ci.ci_type else ci.ci_module ^ "." ^ T.bare ci.ci_type in
    let candidates = List.filter (fun (ci : ctor_info) -> T.bare ci.ci_type = T.bare n) cis in
    let exact = List.filter (fun ci -> suffix (full ci) n || suffix n (full ci)) candidates in
    let pick =
      match exact, candidates with
      | ci :: rest, _ when List.for_all (fun (x : ctor_info) -> x.ci_arg_tys = ci.ci_arg_tys) rest -> Some ci
      | [], [ ci ] -> Some ci
      | [], ci :: rest when List.for_all (fun (x : ctor_info) -> x.ci_arg_tys = ci.ci_arg_tys && x.ci_module = ci.ci_module) rest -> Some ci
      | _ -> None
    in
    match pick with
    | Some ci -> T.decl_field_types s.d (gen s) ~params:ci.ci_params ~field_tys:ci.ci_arg_tys ~args ~own
    | None -> None)
  | _ -> None

let record_field (s : st) (t : T.t) (field : string) : T.t option =
  match t with
  | T.Record fs -> List.assoc_opt field fs
  | T.Con (n, args, own) -> (
    (* By the type's own name only: a bare-name fallback could read another
       module's record of the same name. *)
    match StrMap.find_opt n s.env.records with
    | Some (params, fields) -> (
      match List.assoc_opt field fields with
      | Some fty -> (
        match T.decl_field_types s.d (gen s) ~params ~field_tys:[ fty ] ~args ~own with
        | Some [ ft ] -> Some ft
        | _ -> None)
      | None -> None)
    | None -> None)
  | _ -> None

(* Bind a pattern's variables against the annotated type of what it matches. *)
let rec bind_pat (s : st) (c : ctx) (p : Ast.pattern) (t : T.t) : ctx =
  let t = match t with T.Hole { h_ty = Some t'; _ } -> t' | t -> t in
  let bind (n : Ast.name) (bt : T.t) (c : ctx) : ctx =
    let bt = if plain_at s n.Ast.span then T.Plain else bt in
    record_annot s n.Ast.span bt;
    if bt <> T.Plain then Hashtbl.replace s.binders n.Ast.span (n.Ast.txt, c.owner);
    { c with scope = (n.Ast.txt, Bound (bt, c.depth)) :: c.scope }
  in
  let all_opaque (c : ctx) : ctx = List.fold_left (fun c n -> bind n T.Opaque c) c (pat_binders p) in
  match p, t with
  | Ast.PatWild _, _ | Ast.PatLit _, _ -> c
  | Ast.PatVar n, _ -> bind n t c
  | Ast.PatAs (inner, n, _), _ -> bind_pat s (bind n t c) inner t
  | _, T.Plain -> List.fold_left (fun c n -> bind n T.Plain c) c (pat_binders p)
  | Ast.PatTuple (ps, _), T.Tuple ts when List.length ps = List.length ts ->
    List.fold_left2 (bind_pat s) c ps ts
  | Ast.PatRecord (fs, _), _ ->
    List.fold_left
      (fun c ((fname : Ast.name), fp) ->
         match record_field s t fname.Ast.txt with
         | Some ft -> bind_pat s c fp ft
         | None -> List.fold_left (fun c n -> bind n T.Opaque c) c (pat_binders fp))
      c fs
  | Ast.PatCon (ctor, ps), T.Con _ -> (
    match ctor_fields s ctor.Ast.txt t with
    | Some fts when List.length fts = List.length ps -> List.fold_left2 (bind_pat s) c ps fts
    | _ -> all_opaque c)
  | Ast.PatOr (ps, _), _ -> (
    (* Every alternative binds the same names, but not always from the same
       part of the value (`((f, _), 0) | ((_, f), 1)`): the body sees the
       first alternative's binders, and each other alternative's flow into
       them. *)
    match ps with
    | [] -> c
    | first :: rest ->
      let c1 = bind_pat s c first t in
      List.iter
        (fun alt ->
           let c2 = bind_pat s c alt t in
           List.iter
             (fun (n : Ast.name) ->
                match List.assoc_opt n.Ast.txt c2.scope, List.assoc_opt n.Ast.txt c1.scope with
                | Some (Bound (b2, _)), Some (Bound (b1, _)) -> flow s b2 b1
                | _ -> ())
             (pat_binders alt))
        rest;
      c1)
  | _ -> all_opaque c

let rec walk (s : st) (c : ctx) (e : Ast.expr) : T.t =
  let sp = span_of_expr e in
  let t = walk_inner s c e in
  (* A tuple is what its parts are.  The tuple a function of several clauses
     is rewritten to match on carries the function's own span, where the
     recorded type is the match's result: reading it there made a tuple
     holding a handle plain whenever the function returned plain data. *)
  let t =
    match e with
    | Ast.ETuple _ -> t
    | _ -> if t <> T.Plain && plain_at s sp then T.Plain else t
  in
  record_annot s sp t;
  t

and unmodelled (s : st) (c : ctx) (sp : Ast.span) ~(cause : string) : T.t =
  if plain_at s sp then T.Plain
  else begin
    add_unknown s.store c.valv ~cause sp;
    T.Opaque
  end

and walk_inner (s : st) (c : ctx) (e : Ast.expr) : T.t =
  match e with
  | Ast.ELit _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> T.Plain
  | Ast.EVar n -> walk_var s c n
  | Ast.EApp (f, args, sp) -> walk_app s c f args sp
  | Ast.EPipe (l, r, sp) -> (
    match r with
    | Ast.EApp (g, args, _) -> walk_app s c g (l :: args) sp
    | _ -> walk_app s c r [ l ] sp)
  | Ast.ELam (ps, body, sp) ->
    let names = List.map (fun (p : Ast.param) -> p.Ast.param_name) ps in
    let t, set = walk_fn_value s c ~params:names ~body in
    s.sites <-
      { rs_span = sp; rs_key = span_of_expr body; rs_kind = Lambda; rs_owner = c.owner; rs_set = set; rs_ty = t }
      :: s.sites;
    t
  | Ast.ELetFn (name, ps, _, body, _) ->
    (* As a standalone expression its value is the function. *)
    let t, _ = walk_let_fn s c name ps body in
    t
  | Ast.EBlock (es, _) -> walk_block s c es
  | Ast.ELet (b, _) ->
    ignore (walk s c b.Ast.bind_expr);
    T.Plain
  | Ast.EMatch (scrut, branches, sp) ->
    let ts = walk s c scrut in
    let join = of_span s sp in
    List.iter
      (fun (br : Ast.branch) ->
         let c' = bind_pat s c br.Ast.branch_pat ts in
         Option.iter (fun g -> ignore (walk s c' g)) br.Ast.branch_guard;
         flow s (walk s c' br.Ast.branch_body) join)
      branches;
    join
  | Ast.EIf (cond, a, b, sp) ->
    ignore (walk s c cond);
    let join = of_span s sp in
    flow s (walk s c a) join;
    flow s (walk s c b) join;
    join
  | Ast.ECond (arms, sp) ->
    let join = of_span s sp in
    List.iter
      (fun (ce, be) ->
         ignore (walk s c ce);
         flow s (walk s c be) join)
      arms;
    join
  | Ast.ECon (name, args, sp) ->
    let ats = List.map (walk s c) args in
    let tyname = match ty_at s sp with Some ty -> (match repr ty with TCon (tn, _) -> Some tn | _ -> None) | None -> None in
    (match field_set_for s (T.bare name.Ast.txt) tyname with
     | Some fs when List.length fs = List.length args ->
       List.iteri
         (fun i ((_, w), a) ->
            field_bound s ~owner:name.Ast.txt ~field:(Printf.sprintf "field %d" (i + 1)) w a
              (span_of_expr (List.nth args i)))
         (List.combine fs ats)
     | _ -> ());
    let r = of_span s sp in
    (match r with
     | T.Plain -> ()
     | _ -> (
       match ctor_fields s name.Ast.txt r with
       | Some fts when List.length fts = List.length ats -> List.iter2 (flow s) ats fts
       | _ ->
         (* The declaration could not be read: everything in the arguments
            may be anywhere in the value. *)
         List.iter
           (fun a ->
              if T.has_opaque a then List.iter (fun v -> add_const s.store v S.unknown_origin) (T.svars r);
              List.iter (fun u -> List.iter (fun v -> add_edge s.store u v) (T.svars r)) (T.svars a))
           ats));
    r
  | Ast.EAtom (_, args, sp) ->
    let ats = List.map (walk s c) args in
    if List.for_all (fun a -> a = T.Plain) ats then T.Plain
    else begin
      add_sink s Untracked sp ~what:"an atom" ats;
      unmodelled s c sp ~cause:"an atom holding a function value"
    end
  | Ast.ETuple (es, _) ->
    let ts = List.map (walk s c) es in
    if List.for_all (fun a -> a = T.Plain) ts then T.Plain else T.Tuple ts
  | Ast.ERecord (fields, sp) -> (
    let fts = List.map (fun ((n : Ast.name), ex) -> (n.Ast.txt, walk s c ex)) fields in
    record_bounds s (ty_at s sp) fields fts;
    match of_span s sp with
    | T.Plain -> T.Plain
    | T.Record rfs as r ->
      List.iter (fun (n, ft) -> match List.assoc_opt n rfs with Some d -> flow s ft d | None -> ()) fts;
      r
    | r ->
      List.iter
        (fun (n, ft) ->
           match record_field s r n with
           | Some d -> flow s ft d
           | None -> flow s ft r)
        fts;
      r)
  | Ast.ERecordUpdate (base, fields, sp) ->
    let bt = walk s c base in
    let r = of_span s sp in
    flow s bt r;
    let fts =
      List.map
        (fun ((n : Ast.name), ex) ->
           let ft = walk s c ex in
           (match record_field s r n.Ast.txt with Some d -> flow s ft d | None -> flow s ft r);
           (n.Ast.txt, ft))
        fields
    in
    record_bounds s (ty_at s sp) fields fts;
    r
  | Ast.EField (ex, name, sp) -> (
    let t = walk s c ex in
    if plain_at s sp then T.Plain
    else
      match record_field s (resolve_holes t) name.Ast.txt with
      | Some ft -> ft
      | None -> unmodelled s c sp ~cause:"a field read the pass could not resolve")
  | Ast.ERestrict (es, body, _) ->
    List.iter (fun x -> ignore (walk s c x)) es;
    let auth =
      match March_caps.Scope_expr.restrict_entries es with
      (* A function value made by module-level code captures nothing: it
         runs under its caller's authority, so a module-level restrict does
         not bound it (parent design §21).  One made by a function value
         that module-level code created does capture, when that one runs. *)
      | Some _ when c.at_module && c.lams = [] -> c.auth
      | Some entries -> S.narrow c.auth ~by:(S.of_entries entries)
      | None -> c.auth
    in
    walk s { c with auth } body
  | Ast.EMock (es, handler, body, sp) ->
    (* `mock SCOPE with HANDLER do BODY end` (ocap phase 7; test builds
       only).  Inside the body an operation the entries cover runs a handler
       function instead, and the mock is part of the authority a closure,
       task or actor created there keeps.  The pass does not model which
       operation reaches which handler field: the enclosing function, and
       every function value created in the body ([in_mock], read by
       [walk_fn_value]), is not tracked. *)
    List.iter (fun x -> ignore (walk s c x)) es;
    ignore (walk s c handler);
    add_unknown s.store c.valv ~cause:"a mock block: its handler may run in place of an operation" sp;
    walk s { c with in_mock = true } body
  | Ast.EAnnot (ex, _, _) -> walk s c ex
  | Ast.EDbg (Some ex, _) -> walk s c ex
  | Ast.ESend (a, b, sp) ->
    ignore (walk s c a);
    add_sink s Message sp [ walk s c b ];
    T.Plain
  | Ast.ESpawn (ex, sp) ->
    (match ex with
     | Ast.ECon (actor, init_args, _) ->
       add_sink s Actor sp (List.map (walk s c) init_args);
       charge_actor s c actor.Ast.txt sp
     | other -> ignore (walk s c other));
    of_span s sp
  | Ast.ELetQ (p, rhs, k, sp) ->
    let rt = walk s c rhs in
    let payload =
      match resolve_holes rt with T.Con (_, [ ok; _ ], _) -> ok | T.Plain -> T.Plain | _ -> T.Opaque
    in
    let c' = bind_pat s c p payload in
    let kt = walk s c' k in
    let r = of_span s sp in
    flow s kt r;
    flow s rt r;
    r
  | Ast.ELetStar (p, rhs, k, sp) ->
    ignore (walk s c rhs);
    let c' = List.fold_left (fun c n -> bind_name s c n T.Opaque) c (pat_binders p) in
    let kt = walk s c' k in
    let r = of_span s sp in
    flow s kt r;
    r
  | Ast.EAssert (ex, _) ->
    ignore (walk s c ex);
    T.Plain
  | Ast.ESigil (_, ex, sp) ->
    ignore (walk s c ex);
    unmodelled s c sp ~cause:"a sigil"
  | Ast.ERefineMsg (ex, _, _) -> walk s c ex
  | Ast.EProof (p, _) ->
    List.iter (fun x -> ignore (walk s c x)) (Ast.proof_children p);
    T.Plain

and bind_name (s : st) (c : ctx) (n : Ast.name) (t : T.t) : ctx =
  let t = if plain_at s n.Ast.span then T.Plain else t in
  record_annot s n.Ast.span t;
  { c with scope = (n.Ast.txt, Bound (t, c.depth)) :: c.scope }

and walk_block (s : st) (c : ctx) (es : Ast.expr list) : T.t =
  match es with
  | [] -> T.Plain
  | [ last ] -> walk s c last
  | Ast.ELet (b, _) :: rest ->
    let t = walk s c b.Ast.bind_expr in
    walk_block s (bind_pat s c b.Ast.bind_pat t) rest
  | Ast.ELetFn (name, ps, _, body, _) :: rest ->
    let _, c' = walk_let_fn s c name ps body in
    walk_block s c' rest
  | x :: rest ->
    ignore (walk s c x);
    walk_block s c rest

(* A lambda or a local fn: its annotated type and its set. *)
and walk_fn_value ?(self : Ast.name option) (s : st) (c : ctx) ~(params : Ast.name list) ~(body : Ast.expr)
    : T.t * svar =
  let set = fresh s and own = fresh s and valv = fresh s in
  Hashtbl.replace s.store.effects own ();
  Hashtbl.replace s.store.effects valv ();
  let holes = List.map (fun (n : Ast.name) -> (n, T.new_hole ())) params in
  (* The function's type exists before its body is walked, so a local fn's
     calls to itself flow their arguments into its real parameters and take
     its real result (the result is a hole the walked body fills). *)
  let result = T.new_hole () in
  let t =
    match holes with
    | [] -> T.Arrow (T.Plain, result, set)
    | _ -> List.fold_right (fun (_, h) acc -> T.Arrow (h, acc, set)) holes result
  in
  let depth = c.depth + 1 in
  let outer_scope =
    match self with Some n -> (n.Ast.txt, Bound (t, c.depth)) :: c.scope | None -> c.scope
  in
  let scope =
    List.fold_left (fun sc ((n : Ast.name), h) -> (n.Ast.txt, Bound (h, depth)) :: sc) outer_scope holes
  in
  (* What a function value creates is in the set of the one that creates it
     (design §6.1). *)
  (match c.lams with (_, outer) :: _ -> add_edge s.store ~names:false set outer | [] -> ());
  if c.in_mock then
    add_unknown s.store set
      ~cause:"created inside a mock block: it keeps the mock, whose handler may run in place of an operation"
      (span_of_expr body);
  let c' = { c with act = None; own; valv; scope; lams = (depth, set) :: c.lams; depth } in
  let bt = walk s c' body in
  (match result with T.Hole h -> fill_hole s h bt | _ -> ());
  List.iter (fun ((n : Ast.name), h) -> record_annot s n.Ast.span h) holes;
  add_edge s.store ~narrow:c.auth own set;
  (* What arrives through a called or captured value is never narrowed: it
     runs under its own authority (design §6.1).  [`Narrow_values] is the
     unsound rule, kept only to show the oracle catches it. *)
  if s.unsound = Some `Narrow_values then add_edge s.store ~narrow:c.auth valv set
  else add_edge s.store valv set;
  (resolve_holes_result t, set)

and walk_let_fn (s : st) (c : ctx) (name : Ast.name) (ps : Ast.param list) (body : Ast.expr) : T.t * ctx =
  let names = List.map (fun (p : Ast.param) -> p.Ast.param_name) ps in
  let t, set = walk_fn_value ~self:name s c ~params:names ~body in
  s.sites <-
    { rs_span = name.Ast.span; rs_key = span_of_expr body; rs_kind = Local_fn name.Ast.txt; rs_owner = c.owner;
      rs_set = set; rs_ty = t }
    :: s.sites;
  record_annot s name.Ast.span t;
  (t, { c with scope = (name.Ast.txt, Bound (t, c.depth)) :: c.scope })

and use_local (s : st) (c : ctx) (n : Ast.name) (b : binding) : T.t =
  match b with
  | Full ->
    if plain_at s n.Ast.span then T.Plain
    else begin
      let t = of_span s n.Ast.span in
      List.iter (fun v -> add_const s.store v S.full) (T.svars t);
      if T.has_opaque t then add_unknown s.store c.valv ~cause:"an actor's state or message of unknown type" n.Ast.span;
      t
    end
  | Bound (t, depth) ->
    (match t with
     | T.Hole ({ h_ty = None; _ } as h) ->
       h.h_hm <- ty_at s n.Ast.span;
       fill_hole s h (of_span s n.Ast.span)
     | _ -> ());
    List.iter
        (fun (ld, set) ->
           if ld > depth && s.unsound <> Some `Narrow_values then begin
             let why = { why = Printf.sprintf "captures `%s`" n.Ast.txt; rspan = n.Ast.span } in
             List.iter (fun v -> add_edge s.store ~why v set) (T.held t);
             if T.has_opaque t then add_unknown s.store set ~cause:"a captured value the pass does not model" n.Ast.span
           end)
        c.lams;
    t

and walk_var (s : st) (c : ctx) (n : Ast.name) : T.t =
  match List.assoc_opt n.Ast.txt c.scope with
  | Some b -> use_local s c n b
  | None -> (
    if plain_at s n.Ast.span then T.Plain
    else
      match resolve s c.owner n.Ast.txt with
      | Some key when Hashtbl.mem s.let_keys key -> (
        match state_of s key with
        | Done (sc :: _) ->
          let i = { i_fresh = Hashtbl.create 8; i_mapped = Hashtbl.create 4 } in
          let t = subst s i sc.sc_result (ty_at s n.Ast.span) in
          finish_inst s i sc ~why:{ why = Printf.sprintf "uses `%s`" n.Ast.txt; rspan = n.Ast.span };
          t
        | Active (a :: _, _) -> a.a_result
        | _ -> unmodelled s c n.Ast.span ~cause:"a top-level value with no recorded body")
      | Some key -> named_value s c n key
      | None -> builtin_value s c n)

(* A named function read as a value (design §6.1): its reach, narrowed by
   its clause and by the static authority here. *)
and named_value (s : st) (c : ctx) (n : Ast.name) (key : string) : T.t =
  let set = fresh s in
  let why = { why = Printf.sprintf "is `%s`" n.Ast.txt; rspan = n.Ast.span } in
  (match c.lams with (_, outer) :: _ -> add_edge s.store ~names:false set outer | [] -> ());
  let hm = ty_at s n.Ast.span in
  let peel ty = match Option.map repr ty with Some (TArrow (a, b)) -> (Some a, Some b) | _ -> (None, None) in
  let build ~(params : T.t list) ~(result : T.t) ~(sub : T.t -> ty option -> T.t) : T.t option =
    match params with
    | [] -> (
      match Option.map repr hm with
      | Some (TArrow (_, r)) -> Some (T.Arrow (T.Plain, sub result (Some r), set))
      | _ -> None)
    | _ ->
      let rec go ps ty =
        match ps with
        | [] -> Some (sub result ty)
        | p :: rest -> (
          match peel ty with
          | (Some a, b) -> Option.map (fun r -> T.Arrow (sub p (Some a), r, set)) (go rest b)
          | _ -> None)
      in
      go params hm
  in
  let t =
    match state_of s key with
    | Done schemes ->
      let ts =
        List.filter_map
          (fun sc ->
             let i = { i_fresh = Hashtbl.create 8; i_mapped = Hashtbl.create 4 } in
             let t = build ~params:sc.sc_params ~result:sc.sc_result ~sub:(subst s i) in
             mark_scoped s ~key ~written:n.Ast.txt ~sp:n.Ast.span ~label:(fun _ -> "")
               (List.map (fun p -> subst s i p None) sc.sc_params);
             finish_inst s i sc ~why;
             (match t with
              | Some _ ->
                add_const s.store ~why set (S.narrow sc.sc_own ~by:c.auth);
                if sc.sc_kind_params <> [] then
                  add_unknown s.store set ~cause:"an authority check of a computed kind" n.Ast.span;
                add_edge s.store (inst_var s i sc.sc_val) set
              | None -> ());
             t)
          schemes
      in
      (match ts with t :: _ -> Some t | [] -> None)
    | Active (acts, _) ->
      let ts =
        List.filter_map
          (fun a ->
             let t = build ~params:a.a_params ~result:a.a_result ~sub:(fun t _ -> t) in
             mark_scoped s ~key ~written:n.Ast.txt ~sp:n.Ast.span ~label:(fun _ -> "") a.a_params;
             add_edge s.store ~narrow:c.auth a.a_own set;
             add_edge s.store a.a_val set;
             t)
          acts
      in
      (match ts with t :: _ -> Some t | [] -> None)
  in
  s.sites <-
    { rs_span = n.Ast.span; rs_key = n.Ast.span; rs_kind = Named_value n.Ast.txt; rs_owner = c.owner; rs_set = set;
      rs_ty = Option.value ~default:T.Opaque t }
    :: s.sites;
  (* Used as a value, its written scopes still bound what it is handed:
     every argument of a later call flows into the parameter (rule 2). *)
  (match t, Hashtbl.find_opt s.sigs key with
   | Some t, Some g ->
     let rec go t i =
       match t with
       | T.Arrow (p, r, _) ->
         (match Option.bind (List.nth_opt g.g_params i) snd with
          | Some w ->
            List.iter
              (fun (vs, es, bare, top) ->
                 s.store.bounds <-
                   { b_vars = vs; b_set = written_scopes es; b_written = Ast.show_needs es; b_at = n.Ast.span;
                     b_callee = n.Ast.txt; b_param = fst (List.nth g.g_params i); b_field = false; b_bare = bare;
                     b_sig = Some (key, i); b_top = top; b_reach = top || top_reaches (records_of s g) w p vs; b_owner = c.owner;
                     b_returned = false }
                   :: s.store.bounds)
              (scope_bounds (records_of s g) ~public:true w p)
          | None -> ());
         go r (i + 1)
       | _ -> ()
     in
     go t 0
   | _ -> ());
  match t with
  | Some t -> t
  | None ->
    add_unknown s.store set ~cause:"a named function used as a value whose type the pass could not rebuild" n.Ast.span;
    add_unknown s.store c.valv ~cause:"a named function used as a value whose type the pass could not rebuild" n.Ast.span;
    T.Opaque

(* A name that is not local and not a recorded function: a builtin, an
   extern, an actor's `state`, a constructor function. *)
and builtin_value (s : st) (c : ctx) (n : Ast.name) : T.t =
  let t = of_span s n.Ast.span in
  (match t with
   | T.Arrow (_, _, set) ->
     (match List.assoc_opt n.Ast.txt Typecheck_builtins.builtin_cap_table with
      | Some kind ->
        add_const s.store set (S.narrow (S.of_scopes [ { S.kind; arg = None } ]) ~by:c.auth)
          ~why:{ why = Printf.sprintf "is `%s`" n.Ast.txt; rspan = n.Ast.span }
      | None -> ());
     (* It may call anything it is given. *)
     List.iter (fun v -> if v <> set then add_edge s.store v set) (T.svars t);
     s.sites <-
       { rs_span = n.Ast.span; rs_key = n.Ast.span; rs_kind = Named_value n.Ast.txt; rs_owner = c.owner; rs_set = set;
         rs_ty = t }
       :: s.sites
   | T.Plain -> ()
   | _ ->
     List.iter (fun v -> add_const s.store v S.full) (T.svars t);
     if T.has_opaque t then add_unknown s.store c.valv ~cause:"a name the pass could not resolve" n.Ast.span);
  t

(* Apply a function-typed value to arguments: each arrow consumed adds its
   set to the effect of the code that calls it. *)
and apply_value (s : st) (c : ctx) (ft : T.t) (args : T.t list) (sp : Ast.span) ~(what : string) : T.t =
  let why = { why = what; rspan = sp } in
  let rec go ft args =
    let ft = match ft with T.Hole { h_ty = Some t; _ } -> t | t -> t in
    match ft, args with
    | T.Arrow (_, r, set), [] ->
      if s.unsound <> Some `Drop_callee_effect then add_edge s.store ~why set c.valv;
      r
    | T.Arrow (p, r, set), a :: rest ->
      if s.unsound <> Some `Drop_callee_effect then add_edge s.store ~why set c.valv;
      if s.unsound <> Some `Drop_arg_flow then flow s a p;
      (* A function value of unknown origin may do anything with what it is
         handed (design §7; the plan's Q3). *)
      add_sink s Untracked sp ~what ~cond:set [ a ];
      if rest = [] then r else go r rest
    | T.Plain, _ -> T.Plain
    | _ ->
      (* Not an arrow the pass can see: whatever it is may run, and it may
         run anything it is handed. *)
      if plain_at s sp && List.for_all (fun a -> a = T.Plain) args && ft = T.Plain then T.Plain
      else begin
        add_unknown s.store c.valv ~cause:"a call of a value whose function type the pass could not rebuild" sp;
        add_sink s Untracked sp ~what args;
        T.Opaque
      end
  in
  go ft args

and walk_app (s : st) (c : ctx) (f : Ast.expr) (args : Ast.expr list) (sp : Ast.span) : T.t =
  let local = match f with Ast.EVar n -> List.assoc_opt n.Ast.txt c.scope | _ -> None in
  match f, local with
  | Ast.EVar n, Some b ->
    let ft = use_local s c n b in
    let ats = List.map (walk s c) args in
    apply_value s c ft ats sp ~what:(Printf.sprintf "calls `%s`" n.Ast.txt)
  | Ast.EVar n, None -> (
    let ats = List.map (walk s c) args in
    match resolve s c.owner n.Ast.txt with
    | Some key when Hashtbl.mem s.let_keys key ->
      let ft = walk_var s c n in
      apply_value s c ft ats sp ~what:(Printf.sprintf "calls `%s`" n.Ast.txt)
    | Some "Authority.check" ->
      (* A direct authority check is an operation of the kind it names
         (every capability entry point of the stdlib is one). *)
      (match args with kind :: _ -> charge_kind s c kind sp | [] -> ());
      T.Plain
    | Some key -> call_named s c n key args ats sp
    | None -> call_builtin s c n args ats sp)
  | _ ->
    let ft = walk s c f in
    let ats = List.map (walk s c) args in
    let what =
      match f with
      | Ast.EField (_, fld, _) -> Printf.sprintf "calls `.%s`" fld.Ast.txt
      | _ -> "calls a function value"
    in
    apply_value s c ft ats sp ~what

(* The operation an authority check of kind [kind_expr] is: a literal names
   it; the enclosing named function's own parameter makes the function
   kind-parametric (its callers name the kind); anything else is not
   tracked. *)
and charge_kind (s : st) (c : ctx) (kind_expr : Ast.expr) (sp : Ast.span) : unit =
  let param_index (name : string) : int option =
    match c.act, List.assoc_opt name c.scope with
    | Some a, Some (Bound (_, 0)) ->
      let rec find i = function [] -> None | x :: rest -> if x = name then Some i else find (i + 1) rest in
      find 0 a.a_names
    | _ -> None
  in
  match kind_expr with
  | Ast.ELit (Ast.LitString kind, _) when March_caps.Cap_lattice.suggest_cap kind = None ->
    add_const s.store c.own
      (S.of_scopes [ { S.kind; arg = None } ])
      ~why:{ why = Printf.sprintf "checks `%s`" kind; rspan = sp }
  | Ast.EVar p when c.lams = [] && param_index p.Ast.txt <> None -> (
    match c.act, param_index p.Ast.txt with
    | Some a, Some i -> a.a_kind_params <- i :: a.a_kind_params
    | _ -> ())
  | _ -> add_unknown s.store c.own ~cause:"an authority check of a computed kind" sp

(* The source name of the handle a scoped callback receives: the lambda's
   parameter, or the parameter of the named function passed. *)
and scoped_label (s : st) (c : ctx) (args : Ast.expr list) (k : int) : string =
  match List.nth_opt args k with
  | Some (Ast.ELam (p :: _, _, _)) -> p.Ast.param_name.Ast.txt
  | Some (Ast.EVar f) when not (List.mem_assoc f.Ast.txt c.scope) -> (
    match Option.map (bodies_of s) (resolve s c.owner f.Ast.txt) with
    | Some ((p :: _, _) :: _) -> p
    | _ -> "")
  | _ -> ""

and call_named (s : st) (c : ctx) (n : Ast.name) (key : string) (args : Ast.expr list) (ats : T.t list)
    (sp : Ast.span) : T.t =
  let why = { why = Printf.sprintf "calls `%s`" n.Ast.txt; rspan = sp } in
  let lit = literal_scope s.env n.Ast.txt args in
  let nargs = List.length ats in
  let result_ty = ty_at s sp in
  let join = if plain_at s sp then T.Plain else of_span s sp in
  let finish (r : T.t) (params_len : int) : unit =
    (* More arguments than parameters: the rest are applied to the result. *)
    let r =
      if nargs > params_len then
        apply_value s c r (List.filteri (fun k _ -> k >= params_len) ats) sp ~what:why.why
      else r
    in
    flow s r join
  in
  (match state_of s key with
   | Done [] | Active ([], _) ->
     (* A dispatch node (an interface method), an extern, or a function
        with no recorded body. *)
     call_bodiless s c n key args ats sp join
   | Done schemes ->
     let pick = List.filter (fun sc -> List.length sc.sc_params = nargs) schemes in
     let pick = if pick = [] then schemes else pick in
     List.iter
       (fun sc ->
          let i = { i_fresh = Hashtbl.create 8; i_mapped = Hashtbl.create 4 } in
          List.iteri
            (fun k p -> match List.nth_opt ats k with Some a -> bind_actual s i p a | None -> ())
            sc.sc_params;
          List.iteri
            (fun k p ->
               match List.nth_opt ats k with
               | Some a -> if s.unsound <> Some `Drop_arg_flow then flow s ~why a (subst s i p None)
               | None -> ())
            sc.sc_params;
          let r = subst s i sc.sc_result (if nargs <= List.length sc.sc_params then result_ty else None) in
          mark_scoped s ~key ~written:n.Ast.txt ~sp ~label:(scoped_label s c args)
            ~cb:(fun k -> Option.map span_of_expr (List.nth_opt args k))
            (List.map (fun p -> subst s i p None) sc.sc_params);
          finish_inst s i sc ~why;
          add_const s.store ~why c.own (scope_own sc.sc_own lit);
          List.iter
            (fun k -> match List.nth_opt args k with Some a -> charge_kind s c a sp | None -> ())
            sc.sc_kind_params;
          if s.unsound <> Some `Drop_callee_effect then add_edge s.store ~why (inst_var s i sc.sc_val) c.valv;
          finish r (List.length sc.sc_params))
       pick
   | Active (acts, _) ->
     let pick = List.filter (fun a -> List.length a.a_params = nargs) acts in
     let pick = if pick = [] then acts else pick in
     List.iter
       (fun a ->
          if s.unsound <> Some `Drop_arg_flow then
            List.iteri (fun k p -> match List.nth_opt ats k with Some x -> flow s x p | None -> ()) a.a_params;
          mark_scoped s ~key ~written:n.Ast.txt ~sp ~label:(scoped_label s c args)
            ~cb:(fun k -> Option.map span_of_expr (List.nth_opt args k))
            a.a_params;
          add_edge s.store ~why a.a_own c.own;
          add_edge s.store ~why a.a_val c.valv;
          (* Inside a recursive group the kind parameters are not final. *)
          if a.a_kind_params <> [] then
            add_unknown s.store c.own ~cause:"an authority check of a computed kind" sp;
          finish a.a_result (List.length a.a_params))
       pick);
  if Hashtbl.mem s.sigs key then s.store.sig_calls <- (key, c.owner, join) :: s.store.sig_calls;
  (* An argument for a parameter whose public signature writes a set of
     scopes alone is bounded by it (rule 2).  A set with a variable in it
     bounds nothing: the variable is whatever the argument carries. *)
  (match Hashtbl.find_opt s.sigs key with
   | Some g ->
     List.iteri
       (fun k (pname, pty) ->
          match pty, List.nth_opt ats k, List.nth_opt args k with
          | Some w, Some a, Some ae ->
            List.iter
              (fun (vs, es, bare, top) ->
                 s.store.bounds <-
                   { b_vars = vs; b_set = written_scopes es; b_written = Ast.show_needs es;
                     b_at = span_of_expr ae; b_callee = n.Ast.txt; b_param = pname; b_field = false; b_bare = bare;
                     b_sig = Some (key, k); b_top = top; b_reach = top || top_reaches (records_of s g) w a vs; b_owner = c.owner;
                     b_returned = false }
                   :: s.store.bounds)
              (scope_bounds (records_of s g) ~public:true w a)
          | _ -> ())
       g.g_params
   | None -> ());
  (* So is what is passed to a function value the call returns, where the
     result type writes its parameters (`: ((Conn needs ()) -> Conn)`): the
     body is checked against those sets, so a caller that passes more is told
     here, at its own call, and never inside the callee's body. *)
  (match Hashtbl.find_opt s.sigs key, Hashtbl.find_opt s.states key with
   | Some ({ g_ret = Some w; _ } as g), Some (Done (_ :: _)) when nargs = List.length g.g_params ->
     List.iter
       (fun (pw, pt) ->
          let thing = match strip_written pw with Ast.TyNeeds (t, _) -> strip_written t | t -> t in
          let thing = match thing with Ast.TyCon (tn, _) -> T.bare tn.Ast.txt | _ -> "" in
          List.iter
            (fun (vs, es, bare, top) ->
               s.store.bounds <-
                 { b_vars = vs; b_set = written_scopes es; b_written = Ast.show_needs es; b_at = sp;
                   b_callee = n.Ast.txt; b_param = thing; b_field = false; b_bare = bare; b_sig = None; b_top = top;
                   b_reach = false; b_owner = c.owner; b_returned = true }
                 :: s.store.bounds)
            (scope_bounds (records_of s g) ~public:true pw pt))
       (returned_params w join)
   | _ -> ());
  (* An open or lookup may return a table populated elsewhere. A concrete
     element type does not determine the capture set of those values. *)
  (match key with
   | "Vault.open" | "Vault.whereis" | "Vault.ns_get" | "Vault.reserved_open" | "Vault.reserved_whereis"
     when List.exists (fun (_, body) -> Typecheck_builtins.span_is_stdlib (span_of_expr body))
            (bodies_of s key) ->
     builtin_flows s c [] sp join
   | _ -> ());
  join

(* A resolved name with no body of its own. *)
and call_bodiless (s : st) (c : ctx) (n : Ast.name) (key : string) (args : Ast.expr list) (ats : T.t list)
    (sp : Ast.span) (join : T.t) : unit =
  let why = { why = Printf.sprintf "calls `%s`" n.Ast.txt; rspan = sp } in
  let impls =
    List.filter_map
      (fun r ->
         match resolve s key r with
         | Some k when k <> key && bodies_of s k <> [] -> Some k
         | _ -> None)
      (Option.value ~default:[] (Hashtbl.find_opt s.env.fn_refs key))
  in
  if impls <> [] then
    (* An interface method: any impl may run (builder's call 7). *)
    List.iter
      (fun k ->
         let name = { n with Ast.txt = k } in
         let r = call_named s c name k args ats sp in
         flow s r join)
      impls
  else begin
    (* An extern or another bodiless name: its recorded kinds, and the
       builtin rule for what it is handed. *)
    let kinds = Option.value ~default:[] (Hashtbl.find_opt s.env.own_cap_closures key) in
    add_const s.store ~why c.own (S.of_scopes (List.map (fun kind -> { S.kind; arg = None }) kinds));
    builtin_flows ~name:n.Ast.txt s c ats sp join
  end

(* The default capture signature of a builtin (builder's call 8): it may
   call any function value it is handed, and anything in its arguments may
   be in its result.  A function value in the result that no argument
   accounts for came from somewhere the pass cannot see. *)
and builtin_flows ?(name = "") (s : st) (c : ctx) (ats : T.t list) (sp : Ast.span) (join : T.t) : unit =
  let arg_vars = List.concat_map T.svars ats in
  if List.exists T.has_opaque ats then begin
    add_unknown s.store c.valv ~cause:"a builtin handed a value the pass does not model" sp;
    List.iter (fun v -> add_const s.store v S.unknown_origin) (T.svars join)
  end;
  (* A builtin calls only what it can see is a function: an arrow, or a
     declared value holding one.  A value of a type variable is opaque to it. *)
  let rec callable (t : T.t) : svar list =
    match t with
    | T.Plain | T.Opaque | T.Var _ | T.Hole { h_ty = None; _ } -> []
    | T.Hole { h_ty = Some t'; _ } -> callable t'
    | T.Arrow (a, b, v) -> (v :: callable a) @ callable b
    | T.Con (n, _, _) when T.is_handle n -> []
    | T.Con (_, args, so) -> Option.to_list so @ List.concat_map callable args
    | T.Tuple ts -> List.concat_map callable ts
    | T.Record fs -> List.concat_map (fun (_, x) -> callable x) fs
  in
  List.iter (fun v -> add_edge s.store v c.valv) (List.concat_map callable ats);
  (* A builtin may store one argument in another (`vault_set(table, key,
     value)` returns unit): what any argument holds may end up in any other. *)
  List.iteri
    (fun i a ->
       List.iteri
         (fun j b -> if i <> j then List.iter (fun u -> List.iter (fun v -> add_edge s.store u v) (T.svars b)) (T.held a))
         ats)
    ats;
  let rvars = T.svars join in
  List.iter (fun u -> List.iter (fun v -> add_edge s.store u v) rvars) arg_vars;
  if debug && arg_vars = [] && T.svars join <> [] then
    Printf.eprintf "[capture] builtin with a set-carrying result and no set-carrying argument: %s\n" name;
  if arg_vars = [] && not (List.mem name fresh_result_builtins) then begin
    let rec conjured (t : T.t) =
      match t with
      | T.Arrow (a, b, v) ->
        add_unknown s.store v ~cause:"a function value a builtin returned from nowhere the pass can see" sp;
        add_const s.store v S.unknown_origin;
        conjured a;
        conjured b
      | T.Con (n, args, so) ->
        (match so with
         | Some v when T.declared s.d n ->
           add_unknown s.store v ~cause:"a function value a builtin returned from nowhere the pass can see" sp;
           add_const s.store v S.unknown_origin
         | _ -> ());
        List.iter conjured args
      | T.Tuple ts -> List.iter conjured ts
      | T.Record fs -> List.iter (fun (_, x) -> conjured x) fs
      | T.Var (_, v) ->
        add_unknown s.store v ~cause:"a function value a builtin returned from nowhere the pass can see" sp;
        add_const s.store v S.unknown_origin
      | T.Plain | T.Opaque | T.Hole _ -> ()
    in
    conjured join
  end

and call_builtin (s : st) (c : ctx) (n : Ast.name) (args : Ast.expr list) (ats : T.t list) (sp : Ast.span) : T.t =
  let why = { why = Printf.sprintf "calls `%s`" n.Ast.txt; rspan = sp } in
  (match List.assoc_opt n.Ast.txt Typecheck_builtins.builtin_cap_table with
   | Some kind ->
     let own = S.of_scopes [ { S.kind; arg = None } ] in
     add_const s.store ~why c.own (scope_own own (literal_scope s.env n.Ast.txt args))
   | None -> ());
  if List.mem n.Ast.txt dispatching_builtins then
    add_unknown s.store c.valv ~cause:"a builtin that runs callbacks registered elsewhere" sp;
  let join = if plain_at s sp then T.Plain else of_span s sp in
  (match retaining_builtin n.Ast.txt with
   | Some (route, named) ->
     (* The table (or the pid) is where the value goes, not what is kept. *)
     let kept = match route, ats with (Table | Message), _ :: rest -> rest | _ -> ats in
     add_sink s route sp ~what:(if named then n.Ast.txt else "") kept
   | None ->
     if not (runs_now_builtin n.Ast.txt || task_builtin n.Ast.txt) then
       add_sink s Registry sp ~what:n.Ast.txt
         (List.filter (fun a -> match resolve_holes a with T.Arrow _ -> true | _ -> false) ats));
  if join <> T.Plain || List.exists (fun a -> a <> T.Plain) ats then builtin_flows ~name:n.Ast.txt s c ats sp join;
  join

(* `spawn(A)`: the actor's handlers and `init` run under the authority
   current here, so their reach belongs to whoever spawns (design §6.1). *)
and charge_actor (s : st) (c : ctx) (actor : string) (sp : Ast.span) : unit =
  let why = { why = Printf.sprintf "spawns `%s`" actor; rspan = sp } in
  match Option.bind (resolve_actor s c.owner actor) (fun q -> Option.map (fun a -> (q, a)) (Hashtbl.find_opt s.actors q)) with
  | None -> add_unknown s.store c.valv ~cause:"a spawned actor the pass could not find" sp
  | Some (q, info) ->
    List.iter
      (fun hk ->
         match state_of s hk with
         | Done schemes ->
           List.iter
             (fun sc ->
                add_const s.store ~why c.own sc.sc_own;
                let i = { i_fresh = Hashtbl.create 4; i_mapped = Hashtbl.create 1 } in
                finish_inst s i sc ~why;
                add_edge s.store ~why (inst_var s i sc.sc_val) c.valv)
             schemes
         | Active (acts, _) ->
           List.iter
             (fun a ->
                add_edge s.store ~why a.a_own c.own;
                add_edge s.store ~why a.a_val c.valv)
             acts)
      info.ac_handlers;
    (* `init` runs at the spawn, in the actor. *)
    let init_scope = List.map (fun p -> (p, Full)) info.ac_init_params in
    ignore
      (walk s
         { c with owner = q; scope = init_scope @ [ ("state", Full); ("self", Full) ]; at_module = false }
         info.ac_init)

and resolve_actor (s : st) (owner : string) (actor : string) : string option =
  let prefix = March_caps.Cap_rows.ref_prefix ~scopes:s.env.fn_scopes owner in
  if Hashtbl.mem s.actors (prefix ^ actor) then Some (prefix ^ actor)
  else if Hashtbl.mem s.actors actor then Some actor
  else
    Hashtbl.fold
      (fun q _ acc -> if acc = None && T.bare q = T.bare actor then Some q else acc)
      s.actors None

(* ── per-function analysis, one recursive group at a time ───────────────── *)

and state_of (s : st) (key : string) : fstate =
  match Hashtbl.find_opt s.states key with
  | Some (Done _ as d) -> d
  | Some (Active (_, root) as a) ->
    (match s.frames with f :: _ -> f.f_root <- min f.f_root root | [] -> ());
    a
  | None ->
    let bodies = bodies_of s key in
    let depth = List.length s.frames + 1 in
    let frame = { f_depth = depth; f_root = depth; f_vars = []; f_members = [] } in
    s.frames <- frame :: s.frames;
    let is_handler = Hashtbl.mem s.handler_keys key in
    let acts =
      List.map
        (fun (params, (body : Ast.expr)) ->
           let result = if plain_at s (span_of_expr body) then T.Plain else of_span s (span_of_expr body) in
           let a_own = fresh s and a_val = fresh s in
           Hashtbl.replace s.store.effects a_own ();
           Hashtbl.replace s.store.effects a_val ();
           ( { a_params = List.map (fun _ -> T.new_hole ()) params; a_result = result;
               a_result_ty = ty_at s (span_of_expr body); a_own; a_val; a_names = params;
               a_kind_params = [] },
             params, body ))
        bodies
    in
    Hashtbl.replace s.states key (Active (List.map (fun (a, _, _) -> a) acts, depth));
    let auth = match grant_of s key with Some g -> g | None -> S.full in
    let auth = match clause_of s key with Some cl -> S.narrow auth ~by:cl | None -> auth in
    let is_let = Hashtbl.mem s.let_keys key in
    List.iter
      (fun (a, params, body) ->
         let scope =
           if is_handler then
             List.map (fun p -> (p, Full)) params @ [ ("state", Full); ("self", Full) ]
           else List.map2 (fun p h -> (p, Bound (h, 0))) params a.a_params
         in
         let c =
           { owner = key; act = Some a; own = a.a_own; valv = a.a_val; scope; lams = []; depth = 0;
             auth = (if is_let then S.full else auth); at_module = is_let; in_mock = false }
         in
         let bt = walk s c body in
         flow s bt a.a_result)
      acts;
    s.frames <- List.tl s.frames;
    let acts = List.map (fun (a, _, _) -> a) acts in
    if frame.f_root < depth then begin
      (* Part of a recursive group whose root is still being walked. *)
      let parent = match s.frames with f :: _ -> f | [] -> s.top in
      parent.f_root <- min parent.f_root frame.f_root;
      parent.f_vars <- frame.f_vars @ parent.f_vars;
      parent.f_members <- ((key, acts) :: frame.f_members) @ parent.f_members;
      let st' = Active (acts, frame.f_root) in
      Hashtbl.replace s.states key st';
      st'
    end
    else begin
      let value = solve s.store ~ground:false frame.f_vars in
      List.iter
        (fun (k, acts) ->
           let schemes = List.map (generalise s k value) acts in
           let schemes =
             match Hashtbl.find_opt s.sigs k with
             | Some g -> List.map (written_view (records_of s g) g) schemes
             | None -> schemes
           in
           (* The body sees a written input as what the signature lets in. *)
           List.iter (fun sc -> List.iter (fun (v, c) -> add_const s.store v c) sc.sc_written_in) schemes;
           Hashtbl.replace s.states k (Done schemes);
           Hashtbl.replace s.fn_iface k schemes)
        ((key, acts) :: frame.f_members);
      (* Its variables stay solvable for the sites inside it. *)
      s.top.f_vars <- frame.f_vars @ s.top.f_vars;
      Option.get (Hashtbl.find_opt s.states key)
    end

(* ── the result ─────────────────────────────────────────────────────────── *)

type site = {
  s_span : Ast.span;
  s_key : Ast.span;
  s_kind : site_kind;
  s_owner : string;
  s_set : string;
  s_ground : S.t;
  s_reasons : (string * string * Ast.span) list;  (** element, why, where *)
}

(* A scoped handle that leaves its callback (design §7, §8.1 rule 1). *)
type escape = {
  e_label : string;  (** the handle's source name; "" when it has none *)
  e_open : string;  (** the scoped function, as written *)
  e_open_at : Ast.span;
  e_route : route;
  e_at : Ast.span;
  e_what : string;
  e_shape : shape;
  e_why : (string * Ast.span) list;  (** how the handle got there, nearest the handle first *)
}

(* A public signature that does not hold of its body or its callers
   (design §8.1 rules 2 and 3, §7.2; ocap phase 8c). *)
type sig_finding = {
  f_code : string;  (** the diagnostic's slug *)
  f_warning : bool;
  f_at : Ast.span;
  f_message : string;
  f_notes : string list;
  f_fix : March_errors.Errors.fix option;
}

type result = {
  sites : site list;
  type_at : Ast.span -> string option;
  hover_type_at : Ast.span -> string option;
  binders : (Ast.span * string * string) list;  (** where, name, annotated type: bindings that hold a set *)
  fn_types : (string * string) list;  (** "fn f" or "let x", and its printed capture type *)
  unknown_causes : (string * int) list;  (** over everything analysed, the stdlib included *)
  unknown_at : (string * Ast.span) list;  (** each place something was not tracked, and why *)
  escapes : escape list;  (** scoped handles that leave their callback (ocap phase 8b) *)
  signature_findings : sig_finding list;  (** written signatures that do not hold (ocap phase 8c) *)
}

let empty : result =
  { sites = []; type_at = (fun _ -> None); hover_type_at = (fun _ -> None); binders = []; fn_types = []; unknown_causes = []; unknown_at = [];
    escapes = []; signature_findings = [] }

let cmp_span (a : Ast.span) (b : Ast.span) =
  compare (a.Ast.file, a.Ast.start_line, a.Ast.start_col, a.Ast.end_line, a.Ast.end_col)
    (b.Ast.file, b.Ast.start_line, b.Ast.start_col, b.Ast.end_line, b.Ast.end_col)

(* Which of several reasons a report names.  A fixed order, not a table's,
   which any edit to the stdlib changes by shifting the variable numbers: the
   innermost reason (the last position) first, a call before a capture at one
   position, then the variable made first. *)
let by_reason ((u, e) : svar * edge) ((u', e') : svar * edge) : int =
  let rank u e =
    match e.ewhy with
    | None -> (min_int, 0, "", u)
    | Some r -> (-r.rspan.Ast.start_line, -r.rspan.Ast.start_col, r.why, u)
  in
  compare (rank u e) (rank u' e')

(* The kept edges into each variable, in [by_reason] order. *)
let predecessors (st : store) ~(keep : edge -> bool) : (svar, (svar * edge) list) Hashtbl.t =
  let preds : (svar, (svar * edge) list) Hashtbl.t = Hashtbl.create 1024 in
  Hashtbl.iter
    (fun u es ->
       List.iter
         (fun e ->
            if keep e then
              Hashtbl.replace preds e.dst ((u, e) :: Option.value ~default:[] (Hashtbl.find_opt preds e.dst)))
         es)
    st.succ;
  Hashtbl.filter_map_inplace (fun _ ps -> Some (List.stable_sort by_reason ps)) preds;
  preds

(* Every scoped handle that reaches an escape position.  [ground] is the
   solution over the grounding edges too: a handle given to a function is
   followed into that function's own body, so a store two calls away is seen. *)
let find_escapes (st : store) (ground : (svar, S.t) Hashtbl.t) : escape list =
  if st.uses = [] then []
  else begin
    let get v =
      match Hashtbl.find_opt ground v with
      | Some x -> x
      | None -> Option.value ~default:S.empty (Hashtbl.find_opt st.consts v)
    in
    let user (sp : Ast.span) = sp <> Ast.dummy_span && not (Typecheck_builtins.span_is_stdlib sp) in
    (* Why a variable holds [name]: a breadth-first search back from it to a
       variable that has the name as a constant, collecting the reasons. *)
    let preds = predecessors st ~keep:(fun _ -> true) in
    let holds name v = List.mem name (S.names (get v)) in
    let path (name : S.name) (target : svar) : (string * Ast.span) list =
      let seen = Hashtbl.create 32 in
      let q = Queue.create () in
      Hashtbl.replace seen target ();
      Queue.add (target, []) q;
      let found = ref None in
      while !found = None && not (Queue.is_empty q) do
        let v, acc = Queue.pop q in
        let origin =
          List.find_opt
            (fun (c, _) -> List.mem name (S.names c))
            (Option.value ~default:[] (Hashtbl.find_opt st.const_why v))
        in
        match origin with
        | Some (_, r) -> found := Some ((r.why, r.rspan) :: acc)
        | None ->
          List.iter
            (fun (u, e) ->
               if (not (Hashtbl.mem seen u)) && holds name u then begin
                 Hashtbl.replace seen u ();
                 Queue.add (u, (match e.ewhy with Some r -> (r.why, r.rspan) :: acc | None -> acc)) q
               end)
            (Option.value ~default:[] (Hashtbl.find_opt preds v))
      done;
      List.fold_left (fun acc x -> if List.mem x acc then acc else acc @ [ x ]) [] (Option.value ~default:[] !found)
    in
    let use_of (n : S.name) = List.find_opt (fun u -> u.u_name = n) st.uses in
    let out = ref [] in
    let add (u : scoped_use) ~route ~at ~what ~shape ~(target : svar) =
      let why = path u.u_name target in
      (* Report in the program being checked: a position inside a library is
         replaced by the nearest step of the path that is not. *)
      let moved = not (user at) in
      let at =
        if not moved then at
        else
          match List.rev (List.filter (fun (_, sp) -> user sp) why) with
          | (_, sp) :: _ -> sp
          | [] -> if user u.u_at then u.u_at else at
      in
      (* What the library was handed there is not what the program wrote. *)
      let shape = if moved then Itself else shape in
      if not (List.exists (fun e -> e.e_route = route && e.e_at = at) !out) then
        out :=
          { e_label = u.u_name.S.label; e_open = u.u_open; e_open_at = u.u_at; e_route = route; e_at = at;
            e_what = what; e_shape = shape; e_why = why }
          :: !out
    in
    (* The same handle can carry two names: a function with a `scoped`
       parameter that passes its callback on to another one.  The outer use
       is the one the program wrote, so a name that reached another use's
       handle is reported through that use only. *)
    let aliased (n : S.name) (here : S.name list) : bool =
      List.exists
        (fun (u : scoped_use) -> u.u_name <> n && List.mem u.u_name here && List.exists (holds n) u.u_seeds)
        st.uses
    in
    List.iter
      (fun (u : scoped_use) ->
         match List.find_opt (holds u.u_name) u.u_result with
         | Some v when not (aliased u.u_name (S.names (get v))) ->
           add u ~route:Returned ~at:(Option.value ~default:u.u_at u.u_cb) ~what:"" ~shape:u.u_shape ~target:v
         | _ -> ())
      (List.rev st.uses);
    List.iter
      (fun (k : sink) ->
         let live = match k.k_cond with Some v -> S.has_unknown_origin (get v) | None -> true in
         if live then
           List.iter
             (fun v ->
                let here = S.names (get v) in
                List.iter
                  (fun n ->
                     if not (aliased n here) then
                       match use_of n with
                       | Some u -> add u ~route:k.k_route ~at:k.k_at ~what:k.k_what ~shape:k.k_shape ~target:v
                       | None -> ())
                  here)
             k.k_vars)
      (List.rev st.sinks);
    List.sort (fun a b -> cmp_span a.e_at b.e_at) !out
  end

(* A function of the program being checked: judged by where its body is.
   The entry module's functions have bare keys, so one named like a prelude
   function (`compose`) shares the stdlib's key and was skipped. Generated
   code (a stdlib type's derived `Eq`, file `<none>`) is not the program's. *)
let user_body (s : st) (k : string) : bool =
  let written_here (sp : Ast.span) =
    let f = sp.Ast.file in
    f <> "" && f.[0] <> '<' && not (Typecheck_builtins.span_is_stdlib sp)
  in
  (not (Hashtbl.mem s.env.stdlib_fns k))
  || List.exists (fun (_, b) -> written_here (span_of_expr b)) (bodies_of s k)

(* [migrate] (the stdlib's migration, scripts/capture-migrate.sh): every bare
   parameter of a public function that may hold a function value counts as one
   a capturing value reaches, so each function's fix gives them all a capture
   variable. *)
let analyse ?unsound ?(all = false) ?(migrate = false) (env : env) (decls : Ast.decl list) : result =
  Capture_fix.reset ();
  let top = { f_depth = 0; f_root = 0; f_vars = []; f_members = [] } in
  let s =
    { env; d = T.decls_of env; store = new_store (); states = Hashtbl.create 256; frames = []; top;
      hv = Hashtbl.create 64; known = Hashtbl.create 1024; let_keys = Hashtbl.create 64; clauses = Hashtbl.create 16; extra_bodies = Hashtbl.create 16; actors = Hashtbl.create 16;
      handler_keys = Hashtbl.create 32; mod_uses = Hashtbl.create 16; mod_aliases = Hashtbl.create 16; sites = []; annot = Hashtbl.create 256; binders = Hashtbl.create 256; fn_iface = Hashtbl.create 256;
      scoped = Hashtbl.copy env.scoped_params; sigs = Hashtbl.create 64; field_sets = Hashtbl.create 64;
      none_recorded =
        not (Hashtbl.fold (fun k _ acc -> acc || not (Hashtbl.mem env.stdlib_fns k)) env.fn_row_bodies false);
      unsound }
  in
  scan_decls s decls;
  Hashtbl.iter (fun k _ -> Hashtbl.replace s.known k ()) env.own_cap_closures;
  Hashtbl.iter (fun k _ -> Hashtbl.replace s.known k ()) env.fn_refs;
  Hashtbl.iter (fun k _ -> Hashtbl.replace s.known k ()) env.fn_row_bodies;
  let keys =
    List.sort compare
      (Hashtbl.fold
         (fun k _ acc -> if all || user_body s k then k :: acc else acc)
         env.fn_row_bodies []
       @ Hashtbl.fold (fun k _ acc -> k :: acc) s.extra_bodies [])
  in
  List.iter (fun k -> ignore (state_of s k)) keys;
  let st = s.store in
  let all_vars = List.init st.next Fun.id in
  let local = solve st ~ground:false all_vars in
  let ground = solve st ~ground:true all_vars in
  let ground_body = solve ~body:true st ~ground:true all_vars in
  let get tbl v =
    match Hashtbl.find_opt tbl v with
    | Some x -> x
    | None -> Option.value ~default:S.empty (Hashtbl.find_opt st.consts v)
  in
  (* Predecessors over plain edges, for naming the variables a set depends
     on and for finding the reason of an element. *)
  let preds = predecessors st ~keep:(fun e -> not e.ground_only) in
  let back (v : svar) : (svar * reason option) list =
    (* every variable that reaches [v], with the reasoned edge nearest [v]
       on the way: first those that flow in with no reason given, then those
       behind each reasoned edge, in [predecessors]' order *)
    let seen = Hashtbl.create 16 in
    let out = ref [] in
    let into x = Option.value ~default:[] (Hashtbl.find_opt preds x) in
    let reasoned = ref [] in
    let rec go x (near : reason option) =
      if not (Hashtbl.mem seen x) then begin
        Hashtbl.replace seen x ();
        out := (x, near) :: !out;
        List.iter
          (fun ((u, e) as p) ->
             match (near, e.ewhy) with
             | None, Some _ -> reasoned := p :: !reasoned
             | _ -> go u near)
          (into x)
      end
    in
    go v None;
    List.iter (fun (u, e) -> go u e.ewhy) (List.stable_sort by_reason (List.rev !reasoned));
    List.rev !out
  in
  (* Names for the variables a printed type is polymorphic in: a variable
     with nothing flowing into it that something printed depends on. *)
  let saw_unknown = ref false in
  let printer ?(unknown = "?") () =
    let names : (svar, string) Hashtbl.t = Hashtbl.create 8 in
    let name_of v =
      match Hashtbl.find_opt names v with
      | Some n -> n
      | None ->
        let n = Printf.sprintf "c%d" (Hashtbl.length names + 1) in
        Hashtbl.replace names v n;
        n
    in
    let symbolic : (svar, unit) Hashtbl.t = Hashtbl.create 8 in
    let set v =
      let consts = get local v in
      if S.is_unknown consts then begin
        saw_unknown := true;
        unknown
      end
      else
        let syms =
          List.filter_map
            (fun (u, _) -> if Hashtbl.mem symbolic u then Some (name_of u) else None)
            (back v)
        in
        String.concat ", " (List.filter (fun x -> x <> "") [ S.to_string consts ] @ List.sort_uniq compare syms)
    in
    (symbolic, set)
  in
  (* The input positions of an annotated type: parameters of its arrows. *)
  let rec inputs ?(neg = false) (t : T.t) : svar list =
    match t with
    | T.Plain | T.Opaque | T.Hole { h_ty = None; _ } -> []
    | T.Hole { h_ty = Some t'; _ } -> inputs ~neg t'
    | T.Arrow (a, b, v) -> (if neg then [ v ] else []) @ inputs ~neg:(not neg) a @ inputs ~neg b
    | T.Con (_, args, so) -> (if neg then Option.to_list so else []) @ List.concat_map (inputs ~neg) args
    | T.Tuple ts -> List.concat_map (inputs ~neg) ts
    | T.Record fs -> List.concat_map (fun (_, x) -> inputs ~neg x) fs
    | T.Var (_, v) -> if neg then [ v ] else []
  in
  let owner_inputs (owner : string) : svar list =
    List.concat_map
      (fun sc -> List.concat_map (inputs ~neg:true) sc.sc_params)
      (Option.value ~default:[] (Hashtbl.find_opt s.fn_iface owner))
  in
  let print_ty ?unknown ~(owner : string) (ty : ty) (t : T.t) : string * bool =
    (* Each printed type names its type variables afresh (a, b, ...), so a
       report does not depend on what was printed before it. *)
    reset_tvar_display_names ();
    let symbolic, set = printer ?unknown () in
    List.iter
      (fun v -> if S.is_empty (get local v) then Hashtbl.replace symbolic v ())
      (owner_inputs owner @ inputs t);
    T.pp_flag ~set ty t
  in
  let print_set ~(owner : string) ?(own_ty = T.Plain) (v : svar) : string =
    let symbolic, set = printer () in
    List.iter
      (fun v -> if S.is_empty (get local v) then Hashtbl.replace symbolic v ())
      (owner_inputs owner @ inputs own_ty);
    set v
  in
  let reasons ~(owner : string) ?(own_ty = T.Plain) (v : svar) : (string * string * Ast.span) list =
    let symbolic, _ = printer () in
    let ins = owner_inputs owner @ inputs own_ty in
    List.iter (fun v -> if S.is_empty (get local v) then Hashtbl.replace symbolic v ()) ins;
    let names = Hashtbl.create 4 in
    let reached = back v in
    let out = ref [] in
    let have = Hashtbl.create 8 in
    let note elem why sp =
      if not (Hashtbl.mem have elem) then begin
        Hashtbl.replace have elem ();
        out := (elem, why, sp) :: !out
      end
    in
    List.iter
      (fun (u, near) ->
         List.iter
           (fun (c, (r : reason)) ->
              let r = match near with Some n -> n | None -> r in
              if S.is_unknown c then note "?" r.why r.rspan
              else List.iter (fun sc -> note (S.scope_to_string sc) r.why r.rspan) (S.scopes c))
           (List.rev (Option.value ~default:[] (Hashtbl.find_opt st.const_why u)));
         if Hashtbl.mem symbolic u then begin
           let n =
             match Hashtbl.find_opt names u with
             | Some n -> n
             | None ->
               let n = Printf.sprintf "c%d" (Hashtbl.length names + 1) in
               Hashtbl.replace names u n;
               n
           in
           match near with Some r -> note n r.why r.rspan | None -> ()
         end)
      reached;
    (* One line per element of the solved set.  An element narrowing
       rewrote keeps the reason of the kind it came from. *)
    let all = List.rev !out in
    let final = get local v in
    let kind_of (elem : string) = match String.index_opt elem '(' with Some i -> String.sub elem 0 i | None -> elem in
    let for_scope (sc : S.scope) =
      let text = S.scope_to_string sc in
      match List.find_opt (fun (e, _, _) -> e = text) all with
      | Some r -> Some r
      | None ->
        Option.map
          (fun (_, why, sp) -> (text, why, sp))
          (List.find_opt
             (fun (e, _, _) -> e <> "?" && March_caps.Cap_lattice.cap_subsumes (kind_of e) sc.S.kind) all)
    in
    (if S.is_unknown final then List.filter (fun (e, _, _) -> e = "?") all
     else List.filter_map for_scope (S.scopes final))
    @ List.filter (fun (e, _, _) -> String.length e > 1 && e.[0] = 'c' && not (String.contains e '.')) all
  in
  let sites =
    List.map
      (fun rs ->
         { s_span = rs.rs_span; s_key = rs.rs_key; s_kind = rs.rs_kind; s_owner = rs.rs_owner;
           s_set = print_set ~owner:rs.rs_owner ~own_ty:rs.rs_ty rs.rs_set; s_ground = get ground rs.rs_set;
           s_reasons = reasons ~owner:rs.rs_owner ~own_ty:rs.rs_ty rs.rs_set })
      (List.sort (fun a b -> cmp_span a.rs_span b.rs_span) s.sites)
  in
  let type_at (sp : Ast.span) : string option =
    match Hashtbl.find_opt s.annot sp, Hashtbl.find_opt env.type_map sp with
    | Some t, Some ty ->
      let owner = match Hashtbl.find_opt s.binders sp with Some (_, o) -> o | None -> "" in
      let annotated, any = print_ty ~owner ty t in
      if any then Some annotated else None
    | _ -> None
  in
  let fn_types =
    List.filter_map
      (fun k ->
         match Hashtbl.find_opt s.fn_iface k with
         | Some (sc :: _) ->
           reset_tvar_display_names ();
           let symbolic, set = printer () in
           List.iter
             (fun v -> if S.is_empty (get local v) then Hashtbl.replace symbolic v ())
             (List.concat_map (inputs ~neg:true) sc.sc_params);
           let show (ty : ty option) (t : T.t) : string =
             match ty with Some ty -> T.pp ~set ty t | None -> "_"
           in
           let params = "(" ^ String.concat ", " (List.map2 show sc.sc_param_tys sc.sc_params) ^ ")" in
           let eff =
             String.concat ", "
               (List.filter (fun x -> x <> "") [ (if S.is_unknown sc.sc_own then "?" else S.to_string sc.sc_own); set sc.sc_val ])
           in
           let res =
             match sc.sc_result_ty with
             | Some ty ->
               let r, carries = T.pp_flag ~set ty sc.sc_result in
               if carries && String.length r > 0 && r.[0] <> '(' then "(" ^ r ^ ")" else r
             | None -> "_"
           in
           if Hashtbl.mem s.handler_keys k then None
           else if Hashtbl.mem s.let_keys k then
             (* A module-level value: its type is its initialiser's. *)
             Some ("let " ^ k, match sc.sc_result_ty with Some ty -> T.pp ~set ty sc.sc_result | None -> "_")
           else Some ("fn " ^ k, params ^ " -> " ^ res ^ if eff = "" then "" else " needs " ^ eff)
         | _ -> None)
      keys
  in
  (* For an editor: a set the pass does not track reads as any authority,
     which is what it is treated as, with a line saying so. *)
  let hover_type_at (sp : Ast.span) : string option =
    match Hashtbl.find_opt s.annot sp, Hashtbl.find_opt env.type_map sp with
    | Some t, Some ty ->
      let owner = match Hashtbl.find_opt s.binders sp with Some (_, o) -> o | None -> "" in
      saw_unknown := false;
      let annotated, any = print_ty ~unknown:"IO" ~owner ty t in
      if not any then None
      else if !saw_unknown then Some (annotated ^ "\n-- part of this is not tracked: it is treated as any authority")
      else Some annotated
    | _ -> None
  in
  let binders =
    List.sort
      (fun (a, _, _) (b, _, _) -> cmp_span a b)
      (Hashtbl.fold
         (fun sp (name, _) acc -> match type_at sp with Some t -> (sp, name, t) :: acc | None -> acc)
         s.binders [])
  in
  (* ── written signatures (ocap phase 8c) ── *)
  let quote x = "`" ^ x ^ "`" in
  let findings = ref [] in
  (* The 8c-2 rules are errors in every package, a dependency's code and a
     call held to its signature included: there is no warning period. *)
  let report ?(warning = false) ?fix code at message notes =
    findings :=
      { f_code = code; f_warning = warning; f_at = at; f_message = message; f_notes = notes; f_fix = fix }
      :: !findings
  in
  let user_key k = all || user_body s k in
  let line_of (sp : Ast.span) = sp.Ast.start_line in
  let first_scheme key = match Hashtbl.find_opt s.states key with Some (Done (sc :: _)) -> Some sc | _ -> None in
  (* A bare parameter the capture fix can give a variable. *)
  let fixable_param (g : signature) (w : Ast.ty) (p : T.t) : bool = written_top w = None && covered_by_top (records_of s g) w p <> [] in
  (* A fresh capture variable for a public function's [i]th parameter: the
     same name from every call site, so that `forge fix` applies it once. *)
  let param_var (key : string) (g : signature) (i : int) : string option =
    match Capture_fix.header ~params:g.g_params_span, first_scheme key with
    | Some h, Some sc ->
      let taken = Capture_fix.words ~params:g.g_params_span h in
      let bare_at j =
        match List.nth_opt g.g_params j, List.nth_opt sc.sc_params j with
        | Some (_, Some w), Some p -> fixable_param g w p
        | _ -> false
      in
      let rank = List.length (List.filter bare_at (List.init i Fun.id)) in
      Some (Capture_fix.fresh_var taken rank)
    | _ -> None
  in
  (* The edit giving parameter [i] the variable [v], with the signature as it
     reads afterwards (for the help line). *)
  let param_edit ?narrowed (g : signature) (i : int) (v : string) : (Ast.span * string * string option) option =
    let text = match List.nth_opt g.g_params i with Some (n, _) -> n | None -> "" in
    match List.nth_opt g.g_pspans i with
    | Some name when name <> Ast.dummy_span && narrowed <> None
                     && Capture_fix.param_type_span ~name ~text <> None ->
      (* the narrow form replaces the whole written type (see [param_narrow]) *)
      Option.map
        (fun at ->
           let ins = Option.get narrowed ^ " needs " ^ v in
           let shown =
             Option.bind (Capture_fix.params_text ~params:g.g_params_span) (fun text ->
                 Capture_fix.replace_in ~start:g.g_params_span text at ins)
           in
           (at, ins, Option.map (fun t -> "fn " ^ g.g_name.Ast.txt ^ t) shown))
        (Capture_fix.param_type_span ~name ~text)
    | Some name when name <> Ast.dummy_span ->
      Option.map
        (fun at ->
           let ins = " needs " ^ v in
           let shown =
             Option.bind (Capture_fix.params_text ~params:g.g_params_span) (fun text ->
                 Capture_fix.insert_in ~start:g.g_params_span text at ins)
           in
           (at, ins, Option.map (fun t -> "fn " ^ g.g_name.Ast.txt ^ t) shown))
        (Capture_fix.param_type_end ~name ~text:(match List.nth_opt g.g_params i with Some (n, _) -> n | None -> ""))
    | _ -> None
  in
  (* The parameter of [owner]'s written signature that carries input [u],
     when that parameter is written with a capture variable. *)
  let carried_by (owner : string) (u : svar) : string option =
    match Hashtbl.find_opt s.sigs owner, first_scheme owner with
    | Some g, Some sc ->
      List.find_map
        (fun (i, p) ->
           match List.nth_opt g.g_params i with
           | Some (pname, Some w)
             when List.exists (fun (v, e) -> v = u && match e with Some es -> written_vars es <> [] | None -> false)
                    (written_positions (records_of s g) w p) ->
             Some pname
           | _ -> None)
        (List.mapi (fun i p -> (i, p)) sc.sc_params)
      |> (function
        | Some _ as found -> found
        | None ->
          (* a parameter of the function value it returns, written with a
             capture variable: named by that variable *)
          (match g.g_ret with
           | Some w ->
             List.find_map
               (fun (pw, pt) ->
                  List.find_map
                    (fun (v, e) ->
                       match e with
                       | Some es when v = u -> (match written_vars es with x :: _ -> Some x | [] -> None)
                       | _ -> None)
                    (written_positions (records_of s g) pw pt))
               (returned_params w sc.sc_result)
           | None -> None))
    | _ -> None
  in
  let why_lines (owner : string) (vs : svar list) : string list =
    List.concat_map
      (fun v ->
         List.filter_map
           (fun (elem, why, sp) ->
              if elem = "?" || sp = Ast.dummy_span then None
              else Some (Printf.sprintf "It captures `%s` because it %s (line %d)." elem why (line_of sp)))
           (reasons ~owner v))
      vs
    |> List.sort_uniq compare
  in
  (* Rule 4's verdict for a public function: each parameter it runs whose
     capture variable its clause does not list, with that variable. *)
  let unlisted (key : string) (g : signature) : (string * string) list =
    match Hashtbl.find_opt s.states key with
    | Some (Done schemes) ->
      let listed x = List.mem x g.g_vars in
      List.concat_map
        (fun sc ->
           List.concat
             (List.mapi
                (fun i p ->
                   match List.nth_opt g.g_params i with
                   | Some (pname, Some w) when not (listed pname) ->
                     List.filter_map
                       (fun (v, e) ->
                          match e with
                          | Some es when List.mem (v, sc.sc_val) sc.sc_flows && not (List.exists listed (written_vars es)) ->
                            (match written_vars es with x :: _ -> Some (pname, x) | [] -> None)
                          | _ -> None)
                       (written_positions (records_of s g) w p)
                   | _ -> [])
                sc.sc_params))
        schemes
      |> List.sort_uniq compare
    | _ -> []
  in
  (* A bound's verdict: what the value captures beyond the written set, and
     the caller's parameters with a capture variable whose value reaches it. *)
  let verdict (b : bound) : (S.t * string list) option =
    let got = S.union_all (List.map (fun v -> S.without_names (get ground_body v)) b.b_vars) in
    let carried =
      if b.b_field then []
      else
        let ins =
          owner_inputs b.b_owner
          @ List.concat_map (fun sc -> inputs sc.sc_result)
              (Option.value ~default:[] (Hashtbl.find_opt s.fn_iface b.b_owner))
        in
        List.sort_uniq compare
          (List.filter_map
             (fun (u, _) -> if List.mem u ins then carried_by b.b_owner u else None)
             (List.concat_map back b.b_vars))
    in
    if S.covers ~sup:b.b_set got && carried = [] then None else Some (got, carried)
  in
  (* Parameter [i]'s written type in the narrow form its fix writes the
     variable on ([Capture_fix.narrow]): a position inside it that the body
     hands to the callback keeps the variable when the body's value there
     reaches something; one the caller supplies (what the callback returns)
     is narrowed unless some call site passes an argument that captures
     somewhere inside it (a nested bound does not say where, so then none
     of the caller's positions is narrowed). *)
  let param_narrow (key : string) (g : signature) (i : int) : string option =
    match first_scheme key, List.nth_opt g.g_params i with
    | Some sc, Some (_, Some w) ->
      Option.bind (List.nth_opt sc.sc_params i) (fun p ->
          let supplied =
            List.exists (fun (b : bound) -> b.b_sig = Some (key, i) && (not b.b_top) && verdict b <> None) st.bounds
          in
          Capture_fix.narrow ~keeps_in:(fun _ -> supplied) ~keeps:(fun v -> not (S.is_empty (get local v)))
            ~top_role:`In w p)
    | _ -> None
  in
  (* The bare parameters each public function's fix gives a variable: those
     a capturing value reaches anywhere in the program.  One fix per
     function, the same from every call site, so its edits never collide. *)
  let fix_params : (string, int list) Hashtbl.t = Hashtbl.create 8 in
  List.iter
    (fun (b : bound) ->
       match b.b_sig with
       | Some (key, i) when b.b_bare && b.b_reach && verdict b <> None ->
         Hashtbl.replace fix_params key (i :: Option.value ~default:[] (Hashtbl.find_opt fix_params key))
       | _ -> ())
    st.bounds;
  (* [capture_bare_callback]: a library package's own public functions, the
     same parameters the migration selects.  Writing `needs ()` on one says
     it is pure on purpose ([fixable_param] skips a written set). *)
  let lint_file (g : signature) =
    match !lint_bare_callbacks with
    | Some own -> own g.g_name.Ast.span.Ast.file
    | None -> false
  in
  let lint_params : (string, int list) Hashtbl.t = Hashtbl.create 8 in
  if Option.is_some !lint_bare_callbacks && not migrate then
    Hashtbl.iter
      (fun key (g : signature) ->
         match first_scheme key with
         | Some sc when user_key key && lint_file g ->
           let is =
             List.concat
               (List.mapi
                  (fun i p ->
                     match List.nth_opt g.g_params i with
                     | Some (_, Some w) when fixable_param g w p -> [ i ]
                     | _ -> [])
                  sc.sc_params)
           in
           if is <> [] then begin
             Hashtbl.replace lint_params key is;
             Hashtbl.replace fix_params key (is @ Option.value ~default:[] (Hashtbl.find_opt fix_params key))
           end
         | _ -> ())
      s.sigs;
  if migrate then
    Hashtbl.iter
      (fun key (g : signature) ->
         match first_scheme key with
         | Some sc when user_key key ->
           List.iteri
             (fun i p ->
                match List.nth_opt g.g_params i with
                | Some (_, Some w) when fixable_param g w p ->
                  Hashtbl.replace fix_params key (i :: Option.value ~default:[] (Hashtbl.find_opt fix_params key))
                | _ -> ())
             sc.sc_params
         | _ -> ())
      s.sigs;
  let callee_fix (key : string) (g : signature) : March_errors.Errors.fix option =
    match first_scheme key, Capture_fix.header ~params:g.g_params_span with
    | Some sc, Some h ->
      let idx = List.sort_uniq compare (Option.value ~default:[] (Hashtbl.find_opt fix_params key)) in
      let params =
        List.map
          (fun i ->
             match param_var key g i with
             | Some v -> Option.map (fun (at, ins, _) -> (i, v, at, ins)) (param_edit ?narrowed:(param_narrow key g i) g i v)
             | None -> None)
          idx
      in
      if List.mem None params then None
      else
        let params = List.filter_map Fun.id params in
        (* The body runs what the new variable bounds: the parameter's own
           set, or one inside it (a closure taken out of a list), flows into
           the function's value. *)
        let runs i =
          match List.nth_opt g.g_params i, List.nth_opt sc.sc_params i with
          | Some (_, Some w), Some p -> List.exists (fun v -> List.mem (v, sc.sc_val) sc.sc_flows) (covered_by_top (records_of s g) w p)
          | _ -> false
        in
        let clause =
          List.filter_map (fun (i, v, _, _) -> if runs i then Some v else None) params @ List.map snd (unlisted key g)
          |> List.fold_left (fun acc v -> if List.mem v acc then acc else acc @ [ v ]) []
        in
        let edits =
          List.map (fun (_, _, at, ins) -> March_errors.Errors.FReplace { span = at; text = ins }) params
          @ (match clause with
             | [] -> []
             | vs ->
               Option.to_list
                 (Option.map (fun (at, text) -> March_errors.Errors.FReplace { span = at; text })
                    (Capture_fix.add_to_clause h vs)))
        in
        if edits = [] then None else Some (March_errors.Errors.fix (March_errors.Errors.FMulti edits))
    | _ -> None
  in
  if migrate then
    Hashtbl.iter
      (fun key (g : signature) ->
         if Hashtbl.mem fix_params key && user_key key then
           report ~warning:true ?fix:(callee_fix key g) "capture_into_pure" g.g_name.Ast.span
             (Printf.sprintf "%s has a bare parameter that may hold a function value (migration)." (quote g.g_name.Ast.txt))
             [])
      s.sigs;
  Hashtbl.iter
    (fun key is ->
       match Hashtbl.find_opt s.sigs key with
       | None -> ()
       | Some g ->
         let names = List.filter_map (fun i -> Option.map fst (List.nth_opt g.g_params i)) is in
         let at =
           match List.nth_opt g.g_pspans (List.hd is) with
           | Some sp when sp <> Ast.dummy_span -> sp
           | _ -> g.g_name.Ast.span
         in
         let listed =
           match List.rev_map quote names with
           | [] -> ""
           | [ n ] -> n
           | last :: rest -> String.concat ", " (List.rev rest) ^ " and " ^ last
         in
         (* A parameter of a named type (a record or variant holding
            functions) is named by its type, as [capture_into_pure] does. *)
         let holder i =
           match Option.map strip_written (Option.join (Option.map snd (List.nth_opt g.g_params i))) with
           | Some (Ast.TyCon _ as w) ->
             (try Some (quote (Capture_fix.plain_text w)) with Capture_fix.Unprintable -> Some "its type")
           | _ -> None
         in
         let message =
           match is with
           | [ i ] ->
             (match holder i with
              | Some ty ->
                Printf.sprintf
                  "%s's parameter %s has type %s, whose functions capture nothing: a caller cannot pass one holding a function that uses a capability (one that logs, say)."
                  (quote g.g_name.Ast.txt) listed ty
              | None ->
                Printf.sprintf
                  "%s's parameter %s takes a function that captures nothing: a caller cannot pass one that uses a capability (one that logs, say)."
                  (quote g.g_name.Ast.txt) listed)
           | _ ->
             Printf.sprintf
               "%s's parameters %s take functions that capture nothing: a caller cannot pass ones that use a capability (that log, say)."
               (quote g.g_name.Ast.txt) listed
         in
         (* The fix writes the variable on the parameter and the clause, not
            on the result: when the function returns what a parameter carries
            (`fn map(cmd : Cmd(a), ...) : Cmd(b)`) the result needs it too, so
            the fix is offered but not applied unasked. *)
         let returns_param =
           match first_scheme key with
           | Some sc ->
             let results = T.svars sc.sc_result in
             List.exists
               (fun i ->
                  match List.nth_opt g.g_params i, List.nth_opt sc.sc_params i with
                  | Some (_, Some w), Some p ->
                    List.exists (fun v -> List.exists (fun r -> List.mem (v, r) sc.sc_flows) results) (covered_by_top (records_of s g) w p)
                  | _ -> false)
               is
           | None -> true
         in
         let fix =
           Option.map
             (fun (f : March_errors.Errors.fix) ->
                if returns_param then { f with tier = March_errors.Errors.Maybe_incorrect } else f)
             (callee_fix key g)
         in
         report ~warning:true ?fix March_errors.Errors.Code.capture_bare_callback at message
           [ "A caller whose callback captures gets `capture_into_pure` at their own call, which they cannot fix in this library.";
             "Give it a capture variable (`needs c`), as the fix does; write `needs ()` instead if it is pure on purpose." ])
    lint_params;
  (* Rule 2: an argument where the signature wrote scopes alone, or nothing
     (a public signature's bare position captures nothing, ocap phase 8c-2). *)
  List.iter
    (fun (b : bound) ->
       match verdict b with
       | None -> ()
       | Some (got, carried) -> begin
         let what =
           if not (S.covers ~sup:b.b_set got) then
             quote (if S.is_unknown got then "IO" else S.to_string (S.minus got ~covered_by:b.b_set))
           else
             "what " ^ String.concat " and " (List.map quote carried) ^ if List.length carried = 1 then " carries" else " carry"
         in
         let sig_ = Option.bind b.b_sig (fun (key, i) -> Option.map (fun g -> (key, i, g)) (Hashtbl.find_opt s.sigs key)) in
         let thing =
           match sig_ with
           | Some (_, i, g) when b.b_top ->
             (match Option.map strip_written (Option.join (Option.map snd (List.nth_opt g.g_params i))) with
              | Some (Ast.TyCon (n, _)) -> "a " ^ quote (T.bare n.Ast.txt)
              | _ -> "a function")
           | _ -> "a function"
         in
         let edit =
           match sig_ with
           | Some (key, i, g) when b.b_bare && b.b_reach ->
             Option.bind (param_var key g i) (fun v ->
                 Option.map (fun e -> (v, e)) (param_edit ?narrowed:(param_narrow key g i) g i v))
           | _ -> None
         in
         let fix =
           match edit, sig_ with
           (* The callee may be in another file: its edits then carry that
              file, the fix verification patches it as an overlay, and
              `forge fix` applies it only to a file of the project, never a
              dependency's.  A stdlib callee's signature is not the
              programmer's to edit. *)
           | Some (_, (at, _, _)), Some (key, _, g)
             when at.Ast.file = b.b_at.Ast.file || not (Typecheck_builtins.span_is_stdlib at) ->
             callee_fix key g
           | _ -> None
         in
         let declared =
           match sig_ with
           | Some (_, _, g) ->
             Option.map (fun t -> Printf.sprintf "%s is declared: fn %s%s" (quote b.b_callee) g.g_name.Ast.txt t)
               (Capture_fix.params_text ~params:g.g_params_span)
           | None -> None
         in
         let help =
           match edit with
           | Some _ when fix <> None -> []
           | Some (v, (_, _, Some shown)) ->
             [ Printf.sprintf "If %s should accept %s that captures, give %s a capture variable (`needs %s`): %s"
                 (quote b.b_callee) thing (quote b.b_param) v shown ]
           | _ when b.b_bare ->
             [ Printf.sprintf "If %s should accept %s that captures, give %s a capture variable (`needs c`)."
                 (quote b.b_callee) thing (quote b.b_param) ]
           | _ -> []
         in
         if b.b_returned then begin
           let thing =
             if not b.b_top then "a value"
             else if b.b_param = "" then "a function"
             else "a " ^ quote b.b_param
           in
           let declared =
             Option.bind (Hashtbl.find_opt s.sigs (Option.value ~default:"" (resolve s b.b_owner b.b_callee)))
               (fun g ->
                  match Capture_fix.params_text ~params:g.g_params_span,
                        Option.bind (Capture_fix.header ~params:g.g_params_span) Capture_fix.result_type with
                  | Some ps, Some (ret, _) ->
                    Some (Printf.sprintf "%s is declared: fn %s%s : %s" (quote b.b_callee) g.g_name.Ast.txt ps ret)
                  | _ -> None)
           in
           let notes = why_lines b.b_owner b.b_vars @ Option.to_list declared in
           let untracked = "Part of what it captures is not tracked, so it is treated as any authority." in
           let notes = if b.b_bare && S.is_unknown got then untracked :: notes else notes in
           if b.b_bare then
             report "capture_into_pure" b.b_at
               (Printf.sprintf "%s returns a function that takes %s that captures nothing, but it is given one that captures %s."
                  (quote b.b_callee) thing what)
               (notes
                @ [ Printf.sprintf "If that function should accept %s that captures, give its parameter a capture variable in %s's result type (`needs c`)."
                      thing (quote b.b_callee) ])
           else
             report "capture_exceeds_param" b.b_at
               (Printf.sprintf "%s returns a function that takes %s that captures at most %s, but it is given one that captures %s."
                  (quote b.b_callee) thing (quote b.b_written) what)
               ((if S.is_unknown got then untracked
                 else "That function may use only what the result type writes for its parameter.")
                :: notes)
         end
         else if b.b_bare then
           report ?fix "capture_into_pure" b.b_at
             (Printf.sprintf "%s of %s takes %s that captures nothing, but this one captures %s." (quote b.b_param)
                (quote b.b_callee) thing what)
             (why_lines b.b_owner b.b_vars @ Option.to_list declared @ help)
         else
           report "capture_exceeds_param" b.b_at
             (if b.b_field then
                Printf.sprintf "%s's %s holds a value that captures at most %s, but this one captures %s."
                  (quote b.b_callee) b.b_param (quote b.b_written) what
              else
                Printf.sprintf "%s of %s takes a function that captures at most %s, but this one captures %s."
                  (quote b.b_param) (quote b.b_callee) (quote b.b_written) what)
             ((if S.is_unknown got then "Part of what it captures is not tracked, so it is treated as any authority."
               else if b.b_field then "A field's written set bounds every value put in it."
               else Printf.sprintf "%s may use only what its signature writes for it." (quote b.b_param))
              :: why_lines b.b_owner b.b_vars)
       end)
    (List.rev st.bounds);
  (* Rule 3 and the handle-borrow rule, at each public function's definition. *)
  let reach_from (v : svar) : (svar, unit) Hashtbl.t =
    let seen = Hashtbl.create 32 in
    let rec go x =
      if not (Hashtbl.mem seen x) then begin
        Hashtbl.replace seen x ();
        List.iter
          (fun e -> if e.names && not (Hashtbl.mem st.effects e.dst) then go e.dst)
          (Option.value ~default:[] (Hashtbl.find_opt st.succ x))
      end
    in
    go v;
    seen
  in
  let top_vars (t : T.t) =
    let t = match t with T.Hole { h_ty = Some t'; _ } -> t' | t -> t in
    match t with T.Arrow (_, _, v) | T.Con (_, _, Some v) | T.Var (_, v) -> [ v ] | _ -> []
  in
  (* Each public function with a bare result whose fix writes a set of
     scopes alone: its result type as written, the text the fix writes, and
     the edit. *)
  let result_fixed : (string, string * string * March_errors.Errors.fix_kind) Hashtbl.t = Hashtbl.create 8 in
  Hashtbl.iter
    (fun key (g : signature) ->
       match Hashtbl.find_opt s.states key with
       | Some (Done schemes) when user_key key ->
         let fname = g.g_name.Ast.txt in
         let result_es = Option.bind g.g_ret written_top in
         List.iter
           (fun sc ->
              (* Rule 3: every set the result holds, against the set written
                 nearest above it: its own, or the result type's. *)
              (match g.g_ret with
               | None -> ()
               | Some w ->
                 (* A bare position here is the set [()] (8c-2): it takes the
                    set written nearest above it, or none. *)
                 let top_es = written_top w in
                 let written = written_positions (records_of s g) w sc.sc_result in
                 let checks =
                   List.map
                     (fun (v, e) ->
                        match e, top_es with
                        | Some es, _ | None, Some es -> (v, es, false)
                        | None, None -> (v, [], true))
                     written
                   @ List.filter_map
                       (fun v ->
                          if List.mem_assoc v written || List.mem v (tvar_sets sc.sc_result) then None
                          else Some (v, Option.value ~default:[] top_es, top_es = None))
                       (T.held sc.sc_result)
                 in
                 (* every set the fix writes for: the bare ones (a bare
                    position sits in no written set, so the top is bare) *)
                 let result_own = List.filter_map (fun (v, _, bare) -> if bare then Some v else None) checks in
                 let shown_ty =
                   Option.map fst (Option.bind (Capture_fix.header ~params:g.g_params_span) Capture_fix.result_type)
                 in
                 let ty_text = match shown_ty with Some t -> t | None -> "_" in
                 let thing =
                   match strip_written w with Ast.TyCon (n, _) -> "a " ^ quote (T.bare n.Ast.txt) | _ -> "a function"
                 in
                 (* The result's own set as the body has it, written as source:
                    its scopes and the variables of the parameters it runs. *)
                 let inferred_set () =
                   let consts = S.without_names (List.fold_left (fun a v -> S.union a (get local v)) S.empty result_own) in
                     let run =
                       List.concat_map
                         (fun rv ->
                            List.filter_map
                              (fun (u, _) ->
                                 List.find_map
                                   (fun (i, p) ->
                                      match List.nth_opt g.g_params i with
                                      | Some (_, Some pw) ->
                                        List.find_map
                                          (fun (pv, e) ->
                                             match e with
                                             | Some es when pv = u -> (match written_vars es with x :: _ -> Some x | [] -> None)
                                             (* a bare one its own fix gives a variable *)
                                             | None when pv = u
                                                         && List.mem i (Option.value ~default:[] (Hashtbl.find_opt fix_params key)) ->
                                               param_var key g i
                                             | _ -> None)
                                          (written_positions (records_of s g) pw p)
                                      | _ -> None)
                                   (List.mapi (fun i p -> (i, p)) sc.sc_params))
                              (back rv))
                         result_own
                     in
                     (* one element per scope: a set of several is written
                        `needs (A, B)` inside a type *)
                     let scopes =
                       if S.is_unknown consts then [ "IO" ] else List.map S.scope_to_string (S.scopes consts)
                     in
                     (* A parameter with no written type has no variable to
                        name: a result that runs one cannot be written until
                        the parameter is annotated, so there is no fix. *)
                     let runs_unwritten =
                       List.exists
                         (fun rv ->
                            List.exists
                              (fun (u, _) ->
                                 List.exists
                                   (fun (i, p) ->
                                      match List.nth_opt g.g_params i with
                                      | Some (_, None) -> List.mem u (T.svars p)
                                      | _ -> false)
                                   (List.mapi (fun i p -> (i, p)) sc.sc_params))
                              (back rv))
                         result_own
                     in
                     if runs_unwritten then None
                     else
                     Option.map (fun set -> (set, run = []))
                       (match scopes @ List.sort_uniq compare run with
                        | [] -> None
                        | [ one ] -> Some one
                        | many -> Some ("(" ^ String.concat ", " many ^ ")"))
                 in
                 let result_fix () =
                   match written_top w, Option.bind (Capture_fix.header ~params:g.g_params_span) Capture_fix.result_type,
                         inferred_set () with
                   | None, Some (t, sp), Some (set, scopes_only) ->
                     let written_text = t in
                     (* The set describes what the closure reaches: each
                        position inside it that can hold a function value
                        gets `needs ()`, unless the body hands out a value
                        there that reaches a scope or runs a parameter (see
                        [Capture_fix.narrow]). *)
                     let param_ins = List.concat_map (inputs ~neg:true) sc.sc_params in
                     let keeps v =
                       (not (S.is_empty (get local v))) || List.exists (fun (u, _) -> List.mem u param_ins) (back v)
                     in
                     let t = Option.value ~default:t (Capture_fix.narrow ~keeps ~top_role:`Out w sc.sc_result) in
                     let text = Printf.sprintf "(%s needs %s)" t set in
                     let res = March_errors.Errors.FReplace { span = sp; text } in
                     (* A set naming a pending parameter variable needs that
                        parameter's edit in the same fix, or the variable is
                        bound nowhere. *)
                     if Hashtbl.mem fix_params key then
                       Option.map
                         (fun (f : March_errors.Errors.fix) ->
                            (text, March_errors.Errors.fix (March_errors.Errors.FMulti (March_errors.Errors.fix_edits f.edit @ [ res ]))))
                         (callee_fix key g)
                     else begin
                       (* A set of scopes alone means the same in a wrapper
                          that returns this result: see [carry_result_fixes]. *)
                       if scopes_only then Hashtbl.replace result_fixed key (written_text, text, res);
                       Some (text, March_errors.Errors.fix res)
                     end
                   | _ -> None
                 in
                 let positions =
                   List.concat
                     (List.mapi
                        (fun i p ->
                           match List.nth_opt g.g_params i with
                           | Some (pname, Some w) ->
                             (* a written bare position captures nothing (8c-2) *)
                             List.map (fun (v, e) -> (v, (pname, Some (Option.value ~default:[] e)))) (written_positions (records_of s g) w p)
                           | Some (pname, None) ->
                             List.filter_map
                               (fun v -> if List.mem v (tvar_sets p) then None else Some (v, (pname, None)))
                               (T.svars p)
                           | None -> [])
                        sc.sc_params)
                 in
                 let inputs = List.concat_map (inputs ~neg:true) sc.sc_params in
                 List.iter
                   (fun (rv, es, bare) ->
                      let written_c = written_scopes es and written_v = written_vars es in
                      let consts = S.without_names (get local rv) in
                      let own_bare = bare in
                      let fixed = if own_bare then result_fix () else None in
                      let says =
                        if bare then
                          Printf.sprintf "%s's result type %s means %s that captures nothing" (quote fname) (quote ty_text) thing
                        else Printf.sprintf "%s says its result captures %s" (quote fname) (quote (Ast.show_needs es))
                      in
                      let bare_note =
                        match fixed with
                        | Some (text, _) ->
                          [ Printf.sprintf "To say what it captures, write %s: a trailing `needs` after the result type is the function's own clause." (quote text) ]
                        | None when own_bare ->
                          [ Printf.sprintf "To say what it captures, write `(%s needs ...)`: a trailing `needs` after the result type is the function's own clause." ty_text ]
                        | None -> []
                      in
                      if not (S.covers ~sup:written_c consts) then
                        report ?fix:(Option.map snd fixed) "capture_exceeds_signature" g.g_name.Ast.span
                          (Printf.sprintf "%s, but the value it returns reaches %s." says
                             (quote (if S.is_unknown consts then "IO" else S.to_string (S.minus consts ~covered_by:written_c))))
                          ((if S.is_unknown consts then
                              "Part of what it reaches is not tracked, so it is treated as any authority."
                            else if bare then "A bare type in a public signature captures nothing."
                            else "Widen the set written on the result type, or narrow what the body does.")
                           :: bare_note);
                      List.iter
                        (fun (u, _) ->
                           if List.mem u inputs then
                             match List.assoc_opt u positions with
                             | Some (pname, e) ->
                               let ok =
                                 List.mem pname written_v
                                 || (match e with
                                     | Some es' ->
                                       List.exists (fun x -> List.mem x written_v) (written_vars es')
                                       || (written_vars es' = [] && S.covers ~sup:written_c (written_scopes es'))
                                     | None -> false)
                               in
                               if not ok then
                                 report ?fix:(Option.map snd fixed) "capture_exceeds_signature" g.g_name.Ast.span
                                   (Printf.sprintf "%s, but the value it returns also runs what %s carries." says (quote pname))
                                   (bare_note @ [ (match e with
                                      | Some es' when written_vars es' <> [] ->
                                        Printf.sprintf "Add %s's variable %s to the set written on the result type."
                                          (quote pname) (quote (List.hd (written_vars es')))
                                      | _ ->
                                        Printf.sprintf
                                          "Give %s a capture variable (`needs c`) and write it on the result type too."
                                          (quote pname)) ])
                             | None -> ())
                        (back rv))
                   checks);
              (* §7.2: a handle parameter is borrowed unless the result type names it.
                 A warning in this release: an error with the rest of the rule. *)
              List.iteri
                (fun i p ->
                   match p, List.nth_opt g.g_params i with
                   | T.Con (n, [], Some hv), Some (pname, _) when T.is_handle n ->
                     let named = match result_es with Some es -> List.mem pname (written_vars es) | None -> false in
                     let reach = reach_from hv in
                     let hit vs = List.exists (fun v -> Hashtbl.mem reach v) vs in
                     let note =
                       Printf.sprintf
                         "A public function's handle parameter is borrowed: it may be used, not kept. \
                          This becomes an error in a coming release."
                     in
                     List.iter
                       (fun (k : sink) ->
                          let live = match k.k_cond with Some v -> S.has_unknown_origin (get ground v) | None -> true in
                          if live && hit k.k_vars then
                            (* A store inside a library function is reported at
                               the function that handed it the handle. *)
                            let at = if Typecheck_builtins.span_is_stdlib k.k_at && not all then g.g_name.Ast.span else k.k_at in
                            report ~warning:true "capture_borrow_escape" at
                              (Printf.sprintf "%s keeps its handle parameter %s (%s), but its signature does not say so."
                                 (quote fname) (quote pname)
                                 (match k.k_route with
                                  | Table -> "it is stored in a table"
                                  | Message -> "it is sent to an actor"
                                  | Actor -> "it is given to a spawned actor"
                                  | Registry -> if k.k_what = "" then "it is kept to be used later" else "it is kept by " ^ quote k.k_what
                                  | Untracked -> "it is passed to code the compiler cannot follow"
                                  | Returned -> "it is returned"))
                              [ note ])
                       st.sinks;
                     (* Only a written result type can say it: an unwritten one is
                        inferred, as an unannotated parameter is (8c plan, Q1). *)
                     if (not named) && g.g_ret <> None && hit (top_vars sc.sc_result @ T.held sc.sc_result) then
                       report ~warning:true "capture_borrow_escape" g.g_name.Ast.span
                         (Printf.sprintf "%s returns a value that holds its handle parameter %s, but its result type does not say so."
                            (quote fname) (quote pname))
                         [ note;
                           Printf.sprintf "To let it out, name it in the result type: `(%s needs %s)`."
                             (match sc.sc_result_ty with Some ty -> Typecheck_types.pp_ty ty | None -> "T") pname ]
                   | _ -> ())
                (List.map (fun p -> match p with T.Hole { h_ty = Some t; _ } -> t | t -> t) sc.sc_params))
           schemes
       | _ -> ())
    s.sigs;
  (* Rule 4 (8c-2): a public function that runs what a parameter's capture
     variable stands for lists the variable in its clause.  It sets no
     run-time limit (design §4.3): it says that calling the function may run
     what the parameter carries. *)
  Hashtbl.iter
    (fun key (g : signature) ->
       match unlisted key g with
       | [] -> ()
       | missing when user_key key ->
         let fname = g.g_name.Ast.txt in
         let params = List.sort_uniq compare (List.map fst missing) in
         let vars = List.sort_uniq compare (List.map snd missing) in
         let and_ xs = match List.rev xs with [] -> "" | [ x ] -> x | l :: r -> String.concat ", " (List.rev r) ^ " and " ^ l in
         let fix =
           if Hashtbl.mem fix_params key then callee_fix key g
           else
             Option.bind (Capture_fix.header ~params:g.g_params_span) (fun h ->
                 Option.map
                   (fun (at, text) -> March_errors.Errors.fix (March_errors.Errors.FReplace { span = at; text }))
                   (Capture_fix.add_to_clause h vars))
         in
         report ?fix "capture_unlisted_call" g.g_name.Ast.span
           (Printf.sprintf "%s runs %s, which may use what %s %s for, but %s's needs clause does not list %s."
              (quote fname) (and_ (List.map quote params)) (and_ (List.map quote vars))
              (if List.length vars = 1 then "stands" else "stand") (quote fname)
              (match vars with [ v ] -> quote v | _ -> "them"))
           [ Printf.sprintf "A capture variable in the clause sets no run-time limit: it says that calling %s may run what %s carries."
               (quote fname) (and_ (List.map quote params)) ]
       | _ -> ())
    s.sigs;
  (* A wrapper's result.  A public function whose bare result is the result
     of a fixed function (`fn serve() : Conn -> Conn do serve_with_config("x")
     end`) sees that function as its signature writes it, so it reports the
     same code only once the fix is applied, and the fix verifier would see
     one diagnostic become two.  So the fix carries the same edit for each
     such wrapper in the file, and for the wrappers of those, when the
     wrapper's result type is written the same and it has no
     `capture_exceeds_signature` of its own.  The verifier still checks the
     whole edit. *)
  let carry_result_fixes (findings : sig_finding list) : sig_finding list =
    if Hashtbl.length result_fixed = 0 then findings
    else begin
      let returns_result_of : (string, string list) Hashtbl.t = Hashtbl.create 8 in
      let reaches_result (from : svar list) (owner : string) =
        match Hashtbl.find_opt s.states owner with
        | Some (Done schemes) ->
          let targets = List.concat_map (fun sc -> T.svars sc.sc_result) schemes in
          let seen = Hashtbl.create 32 in
          let rec go x =
            List.mem x targets
            || (not (Hashtbl.mem seen x)
                && (Hashtbl.replace seen x ();
                    List.exists (fun e -> e.narrow = None && (not e.ground_only) && go e.dst)
                      (Option.value ~default:[] (Hashtbl.find_opt st.succ x))))
          in
          targets <> [] && List.exists go from
        | _ -> false
      in
      List.iter
        (fun (callee, owner, join) ->
           if callee <> owner && Hashtbl.mem s.sigs owner && reaches_result (T.svars join) owner then
             Hashtbl.replace returns_result_of callee
               (owner :: Option.value ~default:[] (Hashtbl.find_opt returns_result_of callee)))
        st.sig_calls;
      let norm text = String.concat " " (List.filter (( <> ) "") (String.split_on_char ' '
                        (String.map (function '\n' | '\t' | '\r' -> ' ' | ch -> ch) text))) in
      let reported key =
        match Hashtbl.find_opt s.sigs key with
        | Some g ->
          List.exists (fun f -> f.f_code = "capture_exceeds_signature" && f.f_at = g.g_name.Ast.span) findings
        | None -> true
      in
      (* The wrappers of [key] the fix carries to, nearest first, with the
         edit for each. *)
      let wrappers key written text (file : string) =
        let seen = Hashtbl.create 8 in
        Hashtbl.replace seen key ();
        let rec go acc = function
          | [] -> List.rev acc
          | k :: rest ->
            let callers =
              List.sort_uniq compare (Option.value ~default:[] (Hashtbl.find_opt returns_result_of k)) in
            let fresh = List.filter (fun c -> not (Hashtbl.mem seen c)) callers in
            List.iter (fun c -> Hashtbl.replace seen c ()) fresh;
            let ok =
              List.filter_map
                (fun c ->
                   match Hashtbl.find_opt s.sigs c with
                   | Some ({ g_ret = Some w; _ } as g) when user_key c && written_top w = None && not (reported c) ->
                     (match Option.bind (Capture_fix.header ~params:g.g_params_span) Capture_fix.result_type with
                      | Some (t, sp) when norm t = norm written && sp.Ast.file = file ->
                        Some (c, g.g_name.Ast.txt, March_errors.Errors.FReplace { span = sp; text })
                      | _ -> None)
                   | _ -> None)
                fresh
            in
            go (List.rev_append ok acc) (rest @ List.map (fun (c, _, _) -> c) ok)
        in
        List.map (fun (_, name, e) -> (name, e)) (go [] [ key ])
      in
      List.map
        (fun f ->
           match f.f_fix with
           | Some fx when f.f_code = "capture_exceeds_signature" ->
             let edits = March_errors.Errors.fix_edits fx.edit in
             let carried =
               Hashtbl.fold
                 (fun key (written, text, res) acc ->
                    match acc, res with
                    | None, March_errors.Errors.FReplace { span; _ } when List.mem res edits ->
                      (match wrappers key written text span.Ast.file with [] -> None | ws -> Some ws)
                    | _ -> acc)
                 result_fixed None
             in
             (match carried with
              | None -> f
              | Some ws ->
                let names = List.map (fun (n, _) -> quote n) ws in
                let and_ = match List.rev names with
                  | [] -> "" | [ x ] -> x | l :: r -> String.concat ", " (List.rev r) ^ " and " ^ l in
                { f with
                  f_fix = Some { fx with edit = March_errors.Errors.FMulti (edits @ List.map snd ws) };
                  f_notes =
                    f.f_notes
                    @ [ Printf.sprintf "%s %s its result through the same result type, so the fix writes the set there too."
                          and_ (if List.length ws = 1 then "returns" else "return") ] })
           | _ -> f)
        findings
    end
  in
  let findings = ref (carry_result_fixes !findings) in
  let signature_findings =
    List.sort_uniq
      (fun a b -> match cmp_span a.f_at b.f_at with 0 -> compare a.f_message b.f_message | c -> c)
      !findings
  in
  { sites; type_at; hover_type_at; binders; fn_types;
    unknown_causes = List.sort compare (Hashtbl.fold (fun k n acc -> (k, n) :: acc) st.unknown_causes []);
    unknown_at = List.rev st.unknown_at; escapes = find_escapes st ground; signature_findings }

(* ── `march --dump-captures` ────────────────────────────────────────────── *)

let render ~(file : string) (r : result) : string =
  let b = Buffer.create 1024 in
  let mine (sp : Ast.span) = sp.Ast.file = file in
  let pos (sp : Ast.span) = Printf.sprintf "%d:%d" sp.Ast.start_line sp.Ast.start_col in
  let sites = List.filter (fun x -> mine x.s_span) r.sites in
  List.iter
    (fun x ->
       let what =
         match x.s_kind with
         | Lambda -> "lambda"
         | Local_fn n -> Printf.sprintf "local fn `%s`" n
         | Named_value n -> Printf.sprintf "`%s` as a value" n
       in
       let where = if x.s_owner = "" then "at module level" else Printf.sprintf "in `%s`" x.s_owner in
       Buffer.add_string b
         (Printf.sprintf "%-7s%s %s  %s\n" (pos x.s_span) what where
            (if x.s_set = "" then "captures nothing" else "needs " ^ x.s_set));
       List.iter
         (fun (elem, why, sp) ->
            Buffer.add_string b
              (Printf.sprintf "         %s  %s%s\n" elem why
                 (if sp.Ast.file = file then Printf.sprintf " (%s)" (pos sp) else "")))
         x.s_reasons)
    sites;
  List.iter
    (fun (sp, name, t) ->
       if mine sp then Buffer.add_string b (Printf.sprintf "%-7slet %s : %s\n" (pos sp) name t))
    r.binders;
  List.iter (fun (k, t) -> Buffer.add_string b (Printf.sprintf "%s : %s\n" k t)) r.fn_types;
  List.iter
    (fun (cause, sp) ->
       if mine sp then Buffer.add_string b (Printf.sprintf "%-7snot tracked: %s\n" (pos sp) cause))
    (List.sort_uniq compare r.unknown_at);
  let unknown = List.length (List.filter (fun x -> x.s_set = "?") sites) in
  Buffer.add_string b
    (Printf.sprintf "%d function value%s, %d not tracked\n" (List.length sites)
       (if List.length sites = 1 then "" else "s") unknown);
  Buffer.contents b
