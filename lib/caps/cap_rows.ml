(* Per-function capability rows — R1 stage C.  See cap_rows.mli for the
   design rationale (why deps/unknown exist, and why an opaque ARGUMENT does
   not set unknown while an opaque HEAD does). *)

module A = March_ast.Ast

type arg_shape =
  | ASParams of string list
  | ASName of string
  | ASInline
  | ASOpaque

type seed = {
  sd_params : string list;
  sd_deps : string list;
  sd_unknown : bool;
  sd_calls : (string * arg_shape list) list;
}

let empty_seed =
  { sd_params = []; sd_deps = []; sd_unknown = false; sd_calls = [] }

let merge_seed (a : seed) (b : seed) : seed =
  {
    sd_params =
      (if List.length b.sd_params > List.length a.sd_params then b.sd_params
       else a.sd_params);
    sd_deps = List.sort_uniq compare (a.sd_deps @ b.sd_deps);
    sd_unknown = a.sd_unknown || b.sd_unknown;
    sd_calls = a.sd_calls @ b.sd_calls;
  }

(* ── the seed walk ─────────────────────────────────────────────────────── *)

(* How a name currently in scope was bound.  [CParams] is the only
   classification that can produce a dep; [COpaque] is the only one whose
   INVOCATION produces [unknown]. *)
type cls =
  | CParams of string list  (** a parameter of the owner, or an alias of one *)
  | CName of string  (** an alias of a (possibly) top-level function name *)
  | CCharged
      (** a value whose whole reach was already charged to the owner at the
          site that built it: a lambda literal, or the result of a named call
          ([let m = map(g)] charges [g] where [g] is supplied) *)
  | COpaque  (** a value with no traceable creation site *)

let rec pat_binders (p : A.pattern) : string list =
  match p with
  | A.PatVar n -> [ n.A.txt ]
  | A.PatWild _ | A.PatLit _ -> []
  | A.PatCon (_, ps) -> List.concat_map pat_binders ps
  | A.PatTuple (ps, _) | A.PatOr (ps, _) | A.PatAtom (_, ps, _) ->
    List.concat_map pat_binders ps
  | A.PatRecord (fields, _) -> List.concat_map (fun (_, p) -> pat_binders p) fields
  | A.PatAs (p, n, _) -> n.A.txt :: pat_binders p

let seed_of_body (params : string list) (body : A.expr) : seed =
  let deps = ref [] and unknown = ref false and calls = ref [] in
  let add_deps ps = deps := ps @ !deps in
  let lookup scope (n : string) : cls option = List.assoc_opt n scope in
  (* An argument passed to a callee this walk could not identify.  Only the
     parameter case is charged: a name is already a free-variable edge, a
     lambda is already walked, and an opaque value is deliberately not
     charged (see the .mli). *)
  let charge_unknown_callee shapes =
    List.iter (function ASParams ps -> add_deps ps | _ -> ()) shapes
  in
  let rec cls_of_rhs scope (e : A.expr) : cls =
    match e with
    | A.ELam _ -> CCharged
    | A.EVar n -> (
      match lookup scope n.A.txt with Some c -> c | None -> CName n.A.txt)
    | A.EAnnot (inner, _, _) | A.EDbg (Some inner, _) -> cls_of_rhs scope inner
    | A.EApp (A.EVar _, _, _) -> CCharged
    | _ -> COpaque
  and shape scope (e : A.expr) : arg_shape =
    match e with
    | A.ELam _ -> ASInline
    | A.EVar n -> (
      match lookup scope n.A.txt with
      | Some (CParams ps) -> ASParams ps
      | Some (CName g) -> ASName g
      | Some CCharged | Some COpaque -> ASOpaque
      | None -> ASName n.A.txt)
    | A.EAnnot (inner, _, _) -> shape scope inner
    | _ -> ASOpaque
  (* Classify the head of an application, then walk head and arguments. *)
  and app scope (f : A.expr) (args : A.expr list) =
    let shapes = List.map (shape scope) args in
    (match f with
     | A.EVar n -> (
       match lookup scope n.A.txt with
       | Some (CParams ps) ->
         add_deps ps;
         charge_unknown_callee shapes
       | Some (CName g) -> calls := (g, shapes) :: !calls
       | Some CCharged -> charge_unknown_callee shapes
       | Some COpaque ->
         unknown := true;
         charge_unknown_callee shapes
       | None -> calls := (n.A.txt, shapes) :: !calls)
     | A.ELam _ -> ()  (* immediately applied; its body is walked below *)
     | _ ->
       unknown := true;
       charge_unknown_callee shapes);
    (match f with A.EVar _ -> () | _ -> go scope f);
    List.iter (go scope) args
  and go scope (e : A.expr) : unit =
    match e with
    | A.ELit _ | A.EVar _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> ()
    | A.EDbg (Some inner, _) -> go scope inner
    | A.EApp (f, args, _) -> app scope f args
    | A.EPipe (l, r, sp) -> (
      (* Desugar rewrites pipes before the typechecker sees them; the LSP's
         analysis route can still reach this arm.  Treat it as the
         application it becomes so a pipe into a parameter is not lost. *)
      match r with
      | A.EVar _ -> app scope r [ l ]
      | A.EApp (g, args, _) -> app scope g (args @ [ l ])
      | _ ->
        ignore sp;
        go scope l;
        go scope r)
    | A.ECon (_, args, _) | A.EAtom (_, args, _) | A.ETuple (args, _) ->
      List.iter (go scope) args
    | A.ELam (ps, body, _) ->
      let scope =
        List.map (fun (p : A.param) -> (p.A.param_name.A.txt, COpaque)) ps @ scope
      in
      go scope body
    | A.EBlock (es, _) -> block scope es
    | A.ELet (b, _) -> go scope b.A.bind_expr
    | A.EMatch (scrut, branches, _) ->
      go scope scrut;
      List.iter
        (fun (br : A.branch) ->
           let scope =
             List.map (fun n -> (n, COpaque)) (pat_binders br.A.branch_pat) @ scope
           in
           Option.iter (go scope) br.A.branch_guard;
           go scope br.A.branch_body)
        branches
    | A.ERecord (fields, _) -> List.iter (fun (_, ex) -> go scope ex) fields
    | A.ERecordUpdate (base, fields, _) ->
      go scope base;
      List.iter (fun (_, ex) -> go scope ex) fields
    | A.EField (ex, _, _) -> go scope ex
    | A.EIf (c, t, f, _) ->
      go scope c;
      go scope t;
      go scope f
    | A.ERestrict (es, body, _) ->
      List.iter (go scope) es;
      go scope body
    | A.EMock (es, h, body, _) ->
      List.iter (go scope) es;
      go scope h;
      go scope body
    | A.ECond (arms, _) ->
      List.iter
        (fun (ce, be) ->
           go scope ce;
           go scope be)
        arms
    | A.EAnnot (ex, _, _) | A.ESpawn (ex, _) | A.EAssert (ex, _)
    | A.ESigil (_, ex, _) ->
      go scope ex
    | A.ERefineMsg (ex, _, _) ->
      go scope ex
    | A.EProof (p, _) ->
      List.iter (go scope) (A.proof_children p)
    | A.ESend (a, b, _) ->
      go scope a;
      go scope b
    | A.ELetFn (name, ps, _, body, _) ->
      let inner =
        (name.A.txt, CCharged)
        :: List.map (fun (p : A.param) -> (p.A.param_name.A.txt, COpaque)) ps
        @ scope
      in
      go inner body
    | A.ELetQ (p, result, cont, _) | A.ELetStar (p, result, cont, _) ->
      go scope result;
      let scope = List.map (fun n -> (n, COpaque)) (pat_binders p) @ scope in
      go scope cont
  and block scope (es : A.expr list) : unit =
    match es with
    | [] -> ()
    | A.ELet (b, _) :: rest ->
      go scope b.A.bind_expr;
      let c = cls_of_rhs scope b.A.bind_expr in
      (* A destructuring binder gets the opaque classification: only a bare
         [PatVar] can be said to hold the RHS itself. *)
      let bound =
        match b.A.bind_pat with
        | A.PatVar n -> [ (n.A.txt, c) ]
        | p -> List.map (fun n -> (n, COpaque)) (pat_binders p)
      in
      block (bound @ scope) rest
    | (A.ELetFn (name, _, _, _, _) as e) :: rest ->
      (* A local fn is in scope for the rest of its block, classified as its
         own body classifies it, not as a call of a same-named top-level
         function. *)
      go scope e;
      block ((name.A.txt, CCharged) :: scope) rest
    | e :: rest ->
      go scope e;
      block scope rest
  in
  let scope = List.map (fun p -> (p, CParams [ p ])) params in
  go scope body;
  {
    sd_params = params;
    sd_deps = List.sort_uniq compare !deps;
    sd_unknown = !unknown;
    sd_calls = !calls;
  }

(* How many function bodies have been classified ([seed_of_bodies]); a test
   pins that the bound check classifies only what bounded bodies reach. *)
let bodies_classified = ref 0

let seed_of_bodies (bodies : (string list * A.expr) list) : seed =
  incr bodies_classified;
  List.fold_left
    (fun acc (params, body) -> merge_seed acc (seed_of_body params body))
    empty_seed bodies

(* ── the fixpoint ──────────────────────────────────────────────────────── *)

type row = { caps : string list; deps : string list; unknown : bool }

let empty_row = { caps = []; deps = []; unknown = false }

let ref_prefix ?scopes (owner : string) : string =
  match Option.bind scopes (fun t -> Hashtbl.find_opt t owner) with
  | Some "" -> ""
  | Some s -> s ^ "."
  | None ->
    (match String.rindex_opt owner '.' with
     | Some i -> String.sub owner 0 (i + 1)
     | None -> "")

(* Resolve reference [r] made from inside [owner] against the known
   functions: the owner's module prefix first (a bare reference from inside
   a nested module), then the raw name (an already-dotted reference, or an
   entry-level bare one), then, given [mods], through the `import`s and
   `alias`es of the owner's module and its enclosing modules (`import Shout`
   then `log(..)`; `alias Shout, as: S` then `S.log(..)`; `use A.B` then
   `B.f(..)`).  A path is tried as written and qualified with the module
   that writes it (an import of a sibling nested module).  Last,
   [Entry.f] is the entry module's [f] ([Entry_module]).  Shared by
   [solve], [reaches_unknown] and the typechecker's walks so they cannot
   resolve differently. *)
let rec resolve_ref ?scopes ?mods (known : (string, 'a) Hashtbl.t) (owner : string) (r : string)
  : string option =
  match resolve_written ?scopes ?mods known owner r with
  | Some k -> Some k
  | None ->
    (match March_ast.Entry_module.member r with
     | Some f when Hashtbl.mem known f -> Some f
     | _ -> None)

and resolve_written : 'a. ?scopes:_ -> ?mods:_ -> (string, 'a) Hashtbl.t -> string -> string -> string option =
  fun ?scopes ?mods known owner r ->
  let qualified = ref_prefix ?scopes owner ^ r in
  if Hashtbl.mem known qualified then Some qualified
  else if Hashtbl.mem known r then Some r
  else
    match mods with
    | None -> None
    | Some (mods : (string, string list * (string * string) list) Hashtbl.t) ->
      let known_k k = if Hashtbl.mem known k then Some k else None in
      let first f xs =
        List.fold_left (fun acc x -> match acc with Some _ -> acc | None -> f x) None xs in
      let pre = ref_prefix ?scopes owner in
      let rec enclosing p =
        p :: (if p = "" then []
              else match String.rindex_opt p '.' with
                | Some i -> enclosing (String.sub p 0 i)
                | None -> enclosing "")
      in
      let head, tail =
        match String.index_opt r '.' with
        | Some i -> (String.sub r 0 i, Some (String.sub r (i + 1) (String.length r - i - 1)))
        | None -> (r, None)
      in
      let last p = match String.rindex_opt p '.' with
        | Some i -> String.sub p (i + 1) (String.length p - i - 1) | None -> p in
      (* A module path as module [m] writes it: as written, then relative to [m]. *)
      let spellings m path = if m = "" then [ path ] else [ path; m ^ "." ^ path ] in
      first (fun m ->
          let uses, aliases = Option.value ~default:([], []) (Hashtbl.find_opt mods m) in
          let by_alias =
            first (fun (short, long) ->
                if short <> head then None
                else
                  first (fun long ->
                      match tail with
                      | Some t -> (
                        match known_k (long ^ "." ^ t) with
                        | Some k -> Some k
                        | None -> resolve_ref ?scopes known owner (long ^ "." ^ t))
                      | None -> known_k long)
                    (spellings m long))
              aliases
          in
          match by_alias with
          | Some k -> Some k
          | None when m <> "" && Option.is_some (known_k (m ^ "." ^ r)) -> known_k (m ^ "." ^ r)
          | None ->
            first (fun i ->
                first (fun i ->
                    match known_k (i ^ "." ^ r) with
                    | Some k -> Some k
                    | None -> (
                      match tail with
                      | Some t when last i = head -> known_k (i ^ "." ^ t)
                      | _ -> None))
                  (spellings m i))
              uses)
        (enclosing (if pre = "" then "" else String.sub pre 0 (String.length pre - 1)))

let reaches_unknown ?scopes ?mods ~(known : (string, 'a) Hashtbl.t)
    ~(refs : (string, string list) Hashtbl.t) ~(seed_unknown : string -> bool) (root : string) : bool =
  let visited = Hashtbl.create 64 in
  let rec go = function
    | [] -> false
    | k :: rest when Hashtbl.mem visited k -> go rest
    | k :: rest ->
      Hashtbl.replace visited k ();
      seed_unknown k
      || go
           (List.filter_map (resolve_ref ?scopes ?mods known k)
              (Option.value ~default:[] (Hashtbl.find_opt refs k))
           @ rest)
  in
  go [ root ]

(* The caps-only solve in one pass.

   [solve_fixpoint] resolves every reference again on every sweep, and most of
   a program's functions are the stdlib's and its dependencies', so the sweeps
   cost more than the answer: about 0.6 s per typecheck of a 116-module app.
   This resolves each reference once and walks the graph once (Tarjan): a
   strongly connected component's members all reach the same functions, and a
   component is finished after every component it refers to.

   The table is the fixpoint's, entry for entry:

   - The fixpoint's value for a key of [refs] is [normalize (sort_uniq (the own
     caps of all it reaches, itself included))].  [Cap_lattice.cap_subsumes] is
     ancestor-or-equal in a tree, so the maximal caps of a union do not depend
     on how it was grouped.
   - A key keeps its own caps list as recorded when the value is the same set,
     and a key with [refs] but no own caps ("refs-only") is present only when
     its value is not empty.
   - The fixpoint resolves a reference against the keys of the table it is
     filling, which a refs-only key joins partway through, once its value is not
     empty.  So a reference that resolves to a refs-only key may resolve to
     another key before that one joins: it has several candidates.  The walk
     follows them all, which gives every key at least the fixpoint's value.  If
     at most one candidate of each reference has a value, the rest add nothing
     (and the refs-only ones among them never join), so it gives no more either.
     If two have one, the answer may depend on the sweep order: [None], and
     [solve] runs the fixpoint.  Such references are ordinary ([hash] inside
     [Simd] is [Simd.hash] or the builtin), two candidates that both reach a
     capability are not: every program has the first kind, from the stdlib.

   Iterative, because the whole program's graph is deeper than a JavaScript
   stack (the browser build runs this too). *)
let order_dependent_solves = ref 0

let solve_caps_once ?scopes ?mods ~(own_caps : (string, string list) Hashtbl.t)
    ~(refs : (string, string list) Hashtbl.t) () : (string, row) Hashtbl.t option =
  let known : (string, unit) Hashtbl.t = Hashtbl.create (Hashtbl.length own_caps + 64) in
  Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) own_caps;
  Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) refs;
  (* Every key the fixpoint may resolve [r] to: the first is the one it uses
     once all keys are in the table. *)
  let rec candidates owner r =
    match resolve_ref ?scopes ?mods known owner r with
    | None -> []
    | Some k when Hashtbl.mem own_caps k -> [ k ]
    | Some k ->
      Hashtbl.remove known k;
      let others = candidates owner r in
      Hashtbl.replace known k ();
      k :: others
  in
  let ambiguous = ref [] in
  let resolve owner r =
    let ks = candidates owner r in
    (match ks with _ :: _ :: _ -> ambiguous := ks :: !ambiguous | _ -> ());
    ks
  in
  (* A program has a few dozen distinct values: keep one list for each, so a
     union can drop repeats by address and is rarely computed twice. *)
  let interned : (string list, string list) Hashtbl.t = Hashtbl.create 64 in
  let intern l =
    match Hashtbl.find_opt interned l with
    | Some l' -> l'
    | None -> Hashtbl.replace interned l l; l
  in
  let value_of_set l = intern (Cap_lattice.normalize (List.sort_uniq compare l)) in
  (* Finished keys; a key without [refs] has its own caps for a value. *)
  let value : (string, string list) Hashtbl.t = Hashtbl.create (Hashtbl.length known) in
  let index : (string, int) Hashtbl.t = Hashtbl.create (Hashtbl.length refs) in
  let next = ref 0 and component = Stack.create () in
  let open_frame k =
    let i = !next in
    incr next;
    Hashtbl.replace index k i;
    Stack.push k component;
    let succs =
      List.concat_map (resolve k) (Option.value ~default:[] (Hashtbl.find_opt refs k)) in
    (* key, index, lowlink, successors left, values gathered so far *)
    (k, i, ref i, ref succs, ref [])
  in
  let gather vals v = if v <> [] && not (List.memq v !vals) then vals := v :: !vals in
  (* What the members of an unfinished component have gathered, by member. *)
  let gathered : (string, string list list) Hashtbl.t = Hashtbl.create 64 in
  let finish (k, i, low, _, vals) =
    (match Hashtbl.find_opt own_caps k with
     | Some own when own <> [] -> gather vals (intern own)
     | _ -> ());
    Hashtbl.replace gathered k !vals;
    if !low = i then begin
      let rec pop members all =
        let m = Stack.pop component in
        List.iter (gather all) (Hashtbl.find gathered m);
        Hashtbl.remove gathered m;
        if String.equal m k then m :: members else pop (m :: members) all
      in
      let all = ref [] in
      let members = pop [] all in
      let v = value_of_set (List.concat !all) in
      List.iter (fun m -> Hashtbl.replace value m v) members
    end
  in
  let walk root =
    let frames = Stack.create () in
    Stack.push (open_frame root) frames;
    while not (Stack.is_empty frames) do
      let (_, _, low, succs, vals) as frame = Stack.top frames in
      match !succs with
      | m :: rest ->
        succs := rest;
        (match Hashtbl.find_opt value m with
         | Some v -> gather vals v
         | None ->
           match Hashtbl.find_opt index m with
           | Some j -> low := min !low j   (* in an unfinished component *)
           | None -> Stack.push (open_frame m) frames)
      | [] ->
        ignore (Stack.pop frames);
        finish frame;
        (match Stack.top_opt frames with
         | None -> ()
         | Some (_, _, parent_low, _, parent_vals) ->
           let (k, _, low, _, _) = frame in
           match Hashtbl.find_opt value k with
           | Some v -> gather parent_vals v
           | None -> parent_low := min !parent_low !low)
    done
  in
  Hashtbl.iter (fun k _ -> if not (Hashtbl.mem value k) then walk k) refs;
  let has_value k = Hashtbl.find_opt value k <> Some [] in
  if List.exists (fun ks -> List.compare_length_with (List.filter has_value ks) 1 > 0) !ambiguous
  then begin
    incr order_dependent_solves;
    None
  end else
    let rows : (string, row) Hashtbl.t = Hashtbl.create (Hashtbl.length known) in
    let put k caps = Hashtbl.replace rows k { empty_row with caps } in
    Hashtbl.iter
      (fun k own ->
         match Hashtbl.find_opt value k with
         | Some v when Hashtbl.mem refs k && List.sort compare v <> List.sort compare own -> put k v
         | _ -> put k own)
      own_caps;
    Hashtbl.iter
      (fun k _ ->
         if not (Hashtbl.mem own_caps k) then
           match Hashtbl.find value k with [] -> () | v -> put k v)
      refs;
    Some rows

let solve_fixpoint ?(with_rows = true) ?scopes ?mods ~(own_caps : (string, string list) Hashtbl.t)
    ~(refs : (string, string list) Hashtbl.t)
    ~(seeds : (string, seed) Hashtbl.t) () : (string, row) Hashtbl.t =
  let caps : (string, string list) Hashtbl.t = Hashtbl.create 64 in
  Hashtbl.iter (fun k v -> Hashtbl.replace caps k v) own_caps;
  let deps : (string, string list) Hashtbl.t = Hashtbl.create 64 in
  let unknown : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  Hashtbl.iter
    (fun k (s : seed) ->
       if s.sd_deps <> [] then Hashtbl.replace deps k s.sd_deps;
       if s.sd_unknown then Hashtbl.replace unknown k ())
    seeds;
  (* Resolution is unchanged from the pre-stage-C closure: try the referring
     key's module prefix first (a bare reference from inside a nested module),
     then the raw name (an already-dotted reference, or an entry-level bare
     one).  Membership in [caps] is the "is a known function" test because
     every recording site writes a caps entry, even an empty one. *)
  let resolve = resolve_ref ?scopes ?mods caps in
  let changed = ref true in
  let add_deps key ps =
    let prior = Option.value ~default:[] (Hashtbl.find_opt deps key) in
    let merged = List.sort_uniq compare (ps @ prior) in
    if merged <> List.sort_uniq compare prior then begin
      Hashtbl.replace deps key merged;
      changed := true
    end
  in
  while !changed do
    changed := false;
    Hashtbl.iter
      (fun fn_qname rs ->
         (* Capabilities: identical to the pre-stage-C fixpoint.  The
            [sort_uniq] before [normalize] is load-bearing — [normalize] does
            not drop exact duplicates, so without it the value never compares
            equal to the previous one and the loop spins forever. *)
         let own = Option.value ~default:[] (Hashtbl.find_opt caps fn_qname) in
         let from_refs =
           List.concat_map
             (fun r ->
                match resolve fn_qname r with
                | None -> []
                | Some key -> Option.value ~default:[] (Hashtbl.find_opt caps key))
             rs
         in
         let merged =
           Cap_lattice.normalize (List.sort_uniq compare (own @ from_refs))
         in
         if List.sort compare merged <> List.sort compare own then begin
           Hashtbl.replace caps fn_qname merged;
           changed := true
         end;
         (* An untraceable invocation anywhere in the reach poisons every
            caller: a discharge point that can reach the invoker cannot be
            certified under a narrow grant. *)
         if with_rows && not (Hashtbl.mem unknown fn_qname) then
           if
             List.exists
               (fun r ->
                  match resolve fn_qname r with
                  | Some key -> Hashtbl.mem unknown key
                  | None -> false)
               rs
           then begin
             Hashtbl.replace unknown fn_qname ();
             changed := true
           end)
      refs;
    (* Effect polymorphism: passing one's own parameter into a callee's dep
       position makes it this function's dep too. Skipped entirely when only
       [caps] will be read — see [with_rows] in the .mli. *)
    if with_rows then
    Hashtbl.iter
      (fun fn_qname (s : seed) ->
         List.iter
           (fun (callee, shapes) ->
              match resolve fn_qname callee with
              | None -> ()
              | Some key ->
                let callee_deps =
                  Option.value ~default:[] (Hashtbl.find_opt deps key)
                in
                if callee_deps <> [] then begin
                  let callee_params =
                    match Hashtbl.find_opt seeds key with
                    | Some cs -> cs.sd_params
                    | None -> []
                  in
                  List.iteri
                    (fun i sh ->
                       match List.nth_opt callee_params i with
                       | Some p when List.mem p callee_deps -> (
                         match sh with
                         | ASParams ps -> add_deps fn_qname ps
                         | ASName _ | ASInline | ASOpaque -> ())
                       | _ -> ())
                    shapes
                end)
           s.sd_calls)
      seeds
  done;
  let rows : (string, row) Hashtbl.t = Hashtbl.create 64 in
  Hashtbl.iter
    (fun k cs ->
       Hashtbl.replace rows k
         {
           caps = cs;
           deps = Option.value ~default:[] (Hashtbl.find_opt deps k);
           unknown = Hashtbl.mem unknown k;
         })
    caps;
  (* A function with seeds but no caps entry (no recording site wrote one)
     would otherwise vanish from the row table. *)
  Hashtbl.iter
    (fun k _ ->
       if not (Hashtbl.mem rows k) then
         Hashtbl.replace rows k
           {
             caps = [];
             deps = Option.value ~default:[] (Hashtbl.find_opt deps k);
             unknown = Hashtbl.mem unknown k;
           })
    seeds;
  rows

let solve ?(with_rows = true) ?scopes ?mods ~own_caps ~refs ~seeds () =
  let once =
    if with_rows || Hashtbl.length seeds > 0 then None
    else solve_caps_once ?scopes ?mods ~own_caps ~refs () in
  match once with
  | Some rows -> rows
  | None -> solve_fixpoint ~with_rows ?scopes ?mods ~own_caps ~refs ~seeds ()
