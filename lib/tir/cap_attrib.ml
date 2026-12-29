(* Per-module capability attribution.  See cap_attrib.mli for why this is a
   pre-inline TIR pass rather than a codegen side effect, and for why
   transparent (stdlib) modules are seen through rather than reported. *)

module SSet = Set.Make (String)

(* March builtin name → capability.

   Consults [Typecheck.builtin_cap_table] (keyed by MARCH NAME) FIRST, then
   falls back to [Cap_symbols] (keyed by C SYMBOL) via
   [c_symbol_of_march_name] — NOT [mangle_extern]: the latter records into the
   marker accumulator, and an analysis that walks unreachable-at-emit code
   would mark capabilities the binary never references.

   The March-name lookup was added 2026-08-07 because the C-symbol route alone
   silently missed TEN capability-bearing builtins — every one of IO.Clock's,
   IO.Signal's and IO.Spawn's. [c_symbol_of_march_name] returns its argument
   UNCHANGED for a builtin with no [c_name] (a trampoline-lowered one like
   [task_spawn]), and the bare March name is not a key in [Cap_symbols], so the
   lookup quietly yielded [None] and attribution learned nothing.

   The symptom did not look like a table mismatch. `--cap-strict` reported
   "`IO.Spawn` is used but cannot be attributed to any module — it is reached
   only through indirect calls" on programs that call [task_spawn] directly and
   declare `needs IO.Spawn`; [Unattributed] simply had no better explanation to
   offer. Four of a 24-program sample failed that way, all parallel code, none
   fixable by declaring anything.

   The C-symbol fallback is still required: [Cap_symbols] also keys synthesized
   post-lowering symbols ([march_task_spawn_thunk]) that never appear as a
   March name. Both tables are live; [test_cap_attrib_agreement] asserts they
   agree for every capability-bearing builtin so a third one cannot drift in. *)
let cap_of_call (name : string) : string option =
  match List.assoc_opt name March_typecheck.Typecheck.builtin_cap_table with
  | Some cap -> Some cap
  | None ->
    March_caps.Cap_symbols.cap_of_symbol
      (Llvm_builtins.c_symbol_of_march_name name)

(* A builtin can also appear as a VALUE rather than a call — [apply1(file_read,
   p)] passes it as an atom, and only later does defun synthesize the apply
   wrapper that calls it.  Measured: without this, such a program emitted an
   IO.FileRead marker with NO owner row, so the module that handed out the
   capability escaped attribution entirely.  Charging it to the module that
   passes the value is right: that module is the one granting the authority. *)
let atom_cap ~is_defined ~bound (a : Tir.atom) : string option =
  match a with
  | Tir.AVar v when is_defined v.Tir.v_name || SSet.mem v.Tir.v_name bound -> None
  | Tir.AVar v -> cap_of_call v.Tir.v_name
  | Tir.ADefRef _ | Tir.ALit _ -> None

let bind_vars bound (vs : Tir.var list) =
  List.fold_left (fun s (v : Tir.var) -> SSet.add v.Tir.v_name s) bound vs

(* One walk collecting both halves: the capabilities this body reaches
   directly, and the functions it calls (for the reverse call graph).

   [is_defined n] is true when [n] names a function DEFINED in the module
   being attributed.  A call to such a name is a call to that function, never
   to the builtin of the same bare name: the typechecker resolved the
   shadowing (a module-level `fn dns_resolve` wins over the builtin), and the
   function's own body is walked separately, so any capability it really uses
   still reaches its callers through the call graph.  The entry module's
   functions are unprefixed in TIR, so without this a user `fn dns_resolve(x
   : Int) : Int` was charged IO.Network by name and a compiled build failed
   the ceiling ("module `M` uses `IO.Network` but does not declare `needs
   IO.Network`") for a program that ran fine interpreted.  The typecheck-level
   scans got the same fix on 2026-08-09 (specs/2026-08-09-cap-loose-ends-plan.md,
   Tier 0); this TIR walk had kept the name-only lookup. *)
let rec walk ~is_defined ~bound (caps, callees) (e : Tir.expr) =
  let walk_in bound acc e = walk ~is_defined ~bound acc e in
  let walk = walk_in bound in
  (* A function DEFINED in the module, named by an atom, is a function
     passed as a VALUE ([apply1(File.read, p)]): whoever calls the value
     later, the module passing it hands out that function's authority, so it
     is an edge in the call graph like a direct call.  Without the edge a
     stdlib function passed as a value escaped the compiled ceiling
     (specs/progress/2026-11-17-ocap-tir-ceiling-misses-function-values.md). *)
  let add_atoms (caps, callees) atoms =
    List.fold_left
      (fun (caps, callees) a ->
         let caps =
           match atom_cap ~is_defined ~bound a with
           | Some c -> SSet.add c caps
           | None -> caps
         in
         let callees =
           match a with
           | Tir.AVar v when is_defined v.Tir.v_name
                          && not (SSet.mem v.Tir.v_name bound) ->
             SSet.add v.Tir.v_name callees
           | Tir.ADefRef d when is_defined d.Tir.did_name ->
             SSet.add d.Tir.did_name callees
           | _ -> callees
         in
         (caps, callees))
      (caps, callees) atoms
  in
  match e with
  (* A call through a LOCAL (parameter, let, pattern variable, local fn) is a
     closure call, whatever its name: `fn go(file_read : Int -> Int)` calling
     `file_read(x)` reaches no builtin.  [bound] tracks those names. *)
  | Tir.EApp (v, args) when SSet.mem v.Tir.v_name bound ->
    add_atoms (caps, callees) (args)
  | Tir.EApp (v, args) ->
    let n = v.Tir.v_name in
    let caps =
      if is_defined n then caps
      else match cap_of_call n with Some c -> SSet.add c caps | None -> caps
    in
    add_atoms (caps, SSet.add n callees) args
  | Tir.ELet (v, rhs, body) ->
    walk_in (SSet.add v.Tir.v_name bound) (walk (caps, callees) rhs) body
  | Tir.ESeq (a, b) -> walk (walk (caps, callees) a) b
  | Tir.ECase (scrut, branches, default) ->
    let acc =
      List.fold_left
        (fun a (br : Tir.branch) ->
           walk_in (bind_vars bound br.Tir.br_vars) a br.Tir.br_body)
        (add_atoms (caps, callees) [ scrut ]) branches
    in
    (match default with Some d -> walk acc d | None -> acc)
  (* A lambda lifted into an inner fn_def is still the enclosing module's
     code, so its uses belong to the same owner. *)
  | Tir.ELetRec (fns, body) ->
    let bound =
      List.fold_left (fun s (fd : Tir.fn_def) -> SSet.add fd.Tir.fn_name s)
        bound fns
    in
    let acc =
      List.fold_left
        (fun a (fd : Tir.fn_def) ->
           walk_in (bind_vars bound fd.Tir.fn_params) a fd.Tir.fn_body)
        (caps, callees) fns
    in
    walk_in bound acc body
  (* ECallPtr's CALLEE is not statically known — that is the residual gap the
     .mli documents — but its atoms are still scanned, so a builtin handed to
     it as an argument is attributed. *)
  | Tir.ECallPtr (f, args) -> add_atoms (caps, callees) ((f :: args))
  | Tir.EAtom a -> add_atoms (caps, callees) ([ a ])
  | Tir.ETuple atoms -> add_atoms (caps, callees) (atoms)
  | Tir.ERecord fields -> add_atoms (caps, callees) ((List.map snd fields))
  | Tir.EField (a, _) -> add_atoms (caps, callees) ([ a ])
  | Tir.EUpdate (a, fields) ->
    add_atoms (caps, callees) ((a :: List.map snd fields))
  | Tir.EAlloc (_, atoms) | Tir.EStackAlloc (_, atoms) ->
    add_atoms (caps, callees) (atoms)
  | Tir.EReuse (a, _, atoms) -> add_atoms (caps, callees) ((a :: atoms))
  | Tir.EAllocHole (_, _, atoms, _) -> add_atoms (caps, callees) (atoms)
  | Tir.ESetField (o, _, v) -> add_atoms (caps, callees) ([ o; v ])
  (* RC ops and EFree only ever carry an already-bound local, never a
     top-level function name, but scanning them costs nothing and keeps this
     match exhaustive-by-construction rather than by a catch-all — the shape
     that has repeatedly hidden a missed case in this codebase's cap walks. *)
  | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
  | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a ->
    add_atoms (caps, callees) ([ a ])

(* The module a TIR function belongs to.  See [attribute]'s comments. *)
let owner_of ~(entry : string) (fn_name : string) : string =
  let recorded =
    match Handler_owner.owner_of fn_name with
    | Some _ as o -> o
    | None ->
      (* A generic impl method is recorded under its unspecialized name. *)
      Handler_owner.owner_of (Tir_names.strip_specialization_suffix fn_name)
  in
  match recorded with
  | Some o -> o
  | None ->
    (* An impl method's TIR name is the iface mangling
       `[Prefix.]Iface$Ty.method`.  Taking the last-dot prefix as the owner
       yielded the SYNTHETIC module `Iface$Ty` — which no `needs` line can
       declare for, so a correctly-declared program was unfixably rejected
       ("module `Save$Thing` uses `IO.FileWrite` ...").  The owner is what
       precedes the mangled segment: the module that declared the impl, or
       the entry module when nothing does. *)
    let n =
      if Tir_names.is_iface_mangled fn_name then
        match String.index_opt fn_name '$' with
        | Some j ->
          (match String.rindex_from_opt fn_name j '.' with
           | Some i -> String.sub fn_name 0 i
           | None -> "")
        | None -> fn_name
      else Hot_reload.module_of_name fn_name
    in
    (match n with "" -> entry | o -> o)

let attribute ?(transparent = fun _ -> false)
    ?(transparent_fns = fun _ -> false) (m : Tir.tir_module) :
    (string * string) list =
  (* lower.ml strips the entry file-module's name from its own declarations,
     so an unprefixed function is the entry module's.  Dependency modules
     keep their prefix (verified: @BigLib.load survives to emitted IR). *)
  let entry = if m.Tir.tm_name = "" then "main" else m.Tir.tm_name in
  (* [Handler_owner] first: a synthesized actor-handler name is BARE by
     contract (`Weeble_Zorp` — the spawn symbol and HCR manifest assert the
     short spelling), so deriving ownership from the name charges every
     nested module's handler to the entry module.  Lowering records the
     declaring module out-of-band; only then fall back to the name. *)
  let owner_of = owner_of ~entry in
  (* The entry module is the program itself; seeing through it would leave a
     capability with nowhere to land. *)
  let is_transparent owner = owner <> entry && transparent owner in
  (* Transparency is decided per FUNCTION, not only per owner-module, because
     the PRELUDE's functions are unprefixed — `println$String` names no module,
     so [owner_of] resolves it to the entry module and the module-level test
     can never see through it.  Before [transparent_fns], the console use
     inside the prelude's `println` wrapper was therefore charged to the ENTRY
     module no matter which nested module called it: `mod Outer` containing
     `mod Inner` (with `needs IO.Console`) whose function calls `println` drew
     "module `Outer` uses `IO.Console`" — a violation Inner's declaration
     could not satisfy, and Outer's would mask.  First diagnosed through the
     actor-handler route (the todo blamed the handler's bare name — that gap
     was real too, see [Handler_owner], but fixing it alone changed nothing
     because the capability sat one frame lower, in the wrapper).  The
     [transparent_fns] check deliberately ignores the entry guard above:
     prelude functions' owner IS the entry module, which is exactly why they
     need their own predicate. *)
  (* A test build routes every call of an interceptable IO builtin through a
     generated wrapper ([Mock_dispatch], `__march_dispatch_file_write`), so
     the capability sits in the wrapper, not in the function that made the
     call.  The wrapper is the compiler's, injected into the entry file with
     a bare name: charged as itself it made the ENTRY module, a test module,
     answer for every capability any module of the program uses (a Markdown
     test asked for `needs IO.NetListen` because the library also has a dev
     server).  It is seen through, to the callers a release build charges. *)
  let is_dispatch = March_typecheck.Io_ops_gen.is_dispatch_name in
  let see_through fn_name =
    is_dispatch fn_name || transparent_fns fn_name || is_transparent (owner_of fn_name)
  in

  let direct : (string, SSet.t) Hashtbl.t = Hashtbl.create 64 in
  let callers : (string, string list) Hashtbl.t = Hashtbl.create 256 in
  let defined : (string, unit) Hashtbl.t = Hashtbl.create 256 in
  List.iter
    (fun (fn : Tir.fn_def) -> Hashtbl.replace defined fn.Tir.fn_name ())
    m.Tir.tm_fns;
  (* A lambda is code of the function it was written in.  By this stage Defun
     has lifted it to a top-level apply fn named structurally
     ([$lam0_Socket_write$apply$3]): no ['.'] on purpose, so [owner_of]
     alone resolves it to the ENTRY module, and a stdlib lambda that reaches a
     capability (Socket.write's [fn fd -> tcp_send_all(...)]) was charged to
     the program's entry module instead of seen through to Socket.write's
     callers.  Under `--check` the entry usually declares the capability, which
     hid it; under `march check` (entry `LibCheck`) and the REPL (`Repl`) it
     rejected correct programs.  Defun records each lifted fn's lowering host
     in [Provenance] (clones inherit it), so a function with a recorded host
     that is still defined here is charged AS that host: its capabilities and
     its calls count as the host's own.  A host that is gone (or no record:
     TIR that did not come through this process's Defun) leaves the function
     charged as itself, as before. *)
  let charge_as =
    let memo : (string, string) Hashtbl.t = Hashtbl.create 64 in
    fun (n : string) ->
      match Hashtbl.find_opt memo n with
      | Some r -> r
      | None ->
        let rec up seen n =
          match Provenance.find n with
          | Some { Provenance.host = Some h; _ }
            when h <> n && not (List.mem h seen) && Hashtbl.mem defined h ->
            up (n :: seen) h
          | _ -> n
        in
        let r = up [] n in
        Hashtbl.replace memo n r;
        r
  in
  List.iter
    (fun (fn : Tir.fn_def) ->
       let caps, callees = Reuse_probe.scan_ "walk" (fun (fn : Tir.fn_def) ->
         walk ~is_defined:(Hashtbl.mem defined)
           ~bound:(bind_vars SSet.empty fn.Tir.fn_params)
           (SSet.empty, SSet.empty) fn.Tir.fn_body) fn
       in
       if not (SSet.is_empty caps) then
         Hashtbl.replace direct fn.Tir.fn_name caps;
       SSet.iter
         (fun callee ->
            if Hashtbl.mem defined callee then
              Hashtbl.replace callers callee
                (fn.Tir.fn_name
                 :: Option.value ~default:[] (Hashtbl.find_opt callers callee)))
         callees)
    m.Tir.tm_fns;

  (* Nearest non-transparent owners of [n]'s code, walking the reverse call
     graph.  A dependency that reads a file through File.read is the
     responsible party; attributing it to the stdlib wrapper would report the
     same owner for every dependency in the program and answer nobody's
     question.  Empty when nothing outside the transparent set reaches [n].

     A lifted function ([charge_as n <> n]) is judged as its host.  When that
     finds nobody (a stdlib host run only from an actor handler, a stored
     callback or a spawned task: indirect calls this graph cannot follow), the
     lifted function keeps its own owner, the entry module, as before host
     charging existed: naming the stdlib module would reject every program
     that reaches it, since a stdlib module declares nothing. *)
  let reach_from (start : string) : SSet.t =
    (* Per query: a node's answer is computed once; a node met again while
       its own answer is still being computed (a cycle) contributes nothing
       on that path, its other paths already being walked. *)
    let memo : (string, SSet.t option) Hashtbl.t = Hashtbl.create 16 in
    let rec reach n =
      match Hashtbl.find_opt memo n with
      | Some (Some r) -> r
      | Some None -> SSet.empty
      | None ->
        Hashtbl.replace memo n None;
        let host = charge_as n in
        let r =
          if host <> n then begin
            let r = reach host in
            if SSet.is_empty r then SSet.singleton (owner_of n) else r
          end
          else if not (see_through n) then SSet.singleton (owner_of n)
          else
            List.fold_left (fun acc c -> SSet.union acc (reach c))
              SSet.empty
              (Option.value ~default:[] (Hashtbl.find_opt callers n))
        in
        Hashtbl.replace memo n (Some r);
        r
    in
    reach start
  in
  (* Nothing outside the transparent set reaches it — every caller is stdlib,
     or it is reached only indirectly.  Naming the stdlib module is then the
     honest answer rather than dropping the row. *)
  let responsible_owners fn_name =
    let r = reach_from fn_name in
    if not (SSet.is_empty r) then SSet.elements r
    else if is_dispatch fn_name then
      (* As a release build names the stdlib module the call is written in. *)
      List.sort_uniq compare
        (List.map owner_of (Option.value ~default:[] (Hashtbl.find_opt callers fn_name)))
    else [ owner_of fn_name ]
  in

  let seen : (string * string, unit) Hashtbl.t = Hashtbl.create 32 in
  Hashtbl.iter
    (fun fn_name caps ->
       let owners = responsible_owners fn_name in
       SSet.iter
         (fun cap ->
            List.iter (fun o -> Hashtbl.replace seen (cap, o) ()) owners)
         caps)
    direct;
  Hashtbl.fold (fun k () acc -> k :: acc) seen []
  |> List.sort_uniq compare
