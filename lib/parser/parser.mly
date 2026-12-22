(** March parser — menhir specification.

    Syntax: ML/Elixir hybrid with do/end blocks, fn definitions
    with multi-head pattern matching, pipe operators, atoms,
    and block-scoped let bindings. *)

%{
  open March_ast.Ast

  let mk_span (s, e) =
    let open Lexing in
    { file = s.pos_fname;
      start_line = s.pos_lnum;
      start_col = s.pos_cnum - s.pos_bol;
      end_line = e.pos_lnum;
      end_col = e.pos_cnum - e.pos_bol }

  let mk_name id loc = { txt = id; span = mk_span loc }

  (* A `ptype`'s constructors are private to its module, except for these
     stdlib types, whose constructors are API: callers match on
     `File.NotFound(p)` or return `Seq.Halt(x)`.  Not plain `type`s, because
     that would also put their constructors among the bare names, and a bare
     `NotFound` would then be ambiguous beside `Dns.NotFound`, even under
     `use Dns.*`.  In a user's own module this changes nothing: the type is
     private, so its export hides the constructors anyway. *)
  let ptype_with_api_ctors ~file name =
    List.mem (Filename.basename file, name)
      [ ("file.march", "FileError"); ("file.march", "FileKind");
        ("file.march", "FileStat"); ("seq.march", "Step");
        ("csv.march", "CsvError") ]

  (* Shared by the `doc`-on-a-non-function rules in [decl]. *)
  let doc_not_on_decl_msg =
    "`doc` goes before a function; use a `--` comment here."
  let doc_not_on_decl_hint what =
    Some (Printf.sprintf
      "`doc \"...\"` attaches a doc string to a `fn` or `pfn`. %s don't carry one \xe2\x80\x94 write `-- ...` on the line above instead."
      what)

  (* `@[deprecated("...")]` takes exactly one string literal: the message
     every use site prints (specs/lang/compatibility.md). *)
  let deprecated_form_msg =
    "`@[deprecated]` needs a message saying what to use instead:"
  let deprecated_form_hint = Some "@[deprecated(\"use `new_name` instead\")]"

  (* Shared by the attribute-on-a-type / attribute-on-a-module rules in [decl]. *)
  let attr_not_on_decl_msg =
    "An attribute goes before a `fn` or `pfn`; this declaration does not take one."
  let attr_not_on_decl_hint what =
    Some (Printf.sprintf
      "`@[deprecated(\"...\")]` marks functions only for now. To deprecate %s, deprecate the functions that return or take it, and say so in its module's CHANGELOG entry."
      what)

  (** Raise [ParseError] from an `error` production.  [pos] is the position
      the message is about; [Parse] renders the diagnostic there. *)
  (* The expression payloads of a declaration's attributes: only
     `@[decreases(e, ...)]` carries one (termination design §2.1). *)
  let attr_args_of (attrs : (string * expr list) list) : (string * expr list) list =
    List.filter (fun (_, args) -> args <> []) attrs

  let error_raise ?code ?fix msg hint pos =
    (* The code and fix ride [Errors.parse_error_extra] (see its comment):
       set on EVERY raise so a production without them cannot inherit a
       stale pair from an earlier error. *)
    March_errors.Errors.parse_error_extra := (code, fix);
    raise (March_errors.Errors.ParseError (msg, hint, pos))

  (* A scope string rides in the one [DNeeds] scope string, joined by `;`
     ([scoped_cap_path]); a `;` inside one would read back as a further
     option (`IO.NetConnect("h;no_redirects")` as `("h", no_redirects)`), so
     it is refused where the string is still a string. *)
  let scope_string_ok (s : string) (pos : Lexing.position) : unit =
    if String.contains s ';' then
      error_raise ~code:March_errors.Code.invalid_cap_scope
        (Printf.sprintf "A scope string cannot contain `;`: `\"%s\"`." s)
        (Some "`;` separates a scope's parts; give each name as its own string.")
        pos

  let pos_of_name (n : name) : Lexing.position =
    { Lexing.pos_fname = n.span.file; pos_lnum = n.span.start_line; pos_bol = 0;
      pos_cnum = n.span.start_col }

  (* A type declaration's parameters: `a` (a type) or `n : Int` (a value, only
     on a refinement alias, `type Vec(a, n : Int) = {List(a) | len(_) == n}`). *)
  let plain_tparams (ps : (name * ty option) list option) : name list =
    match ps with
    | None -> []
    | Some ps ->
      List.map (fun ((n : name), k) ->
          match k with
          | None -> n
          | Some _ ->
            error_raise
              (Printf.sprintf "`%s : …` is a value parameter, which only a refinement alias can take:" n.txt)
              (Some "type Vec(a, n : Int) = {List(a) | len(_) == n}")
              (pos_of_name n)) ps

  let alias_decl vis (name : name) (ps : (name * ty option) list option) (rhs : ty) sp : decl =
    let ps = Option.value ps ~default:[] in
    let values = List.filter_map (fun (n, k) -> Option.map (fun t -> (n, t)) k) ps in
    DType (vis, name, List.map fst ps, TDAlias (rhs, values), sp)

  (* `D -> Bool[p]` (the marker [ty_post] puts on `Bool`) is the definer form
     of an abstract refinement, `({x : D | true}) -> {Bool | _ == p(x)}`
     (design 2026-09-20 §1).  A domain that already names its binder keeps it;
     one refined over `_` cannot be referred to, so it is rejected with the
     fix; a tuple domain is ONE tuple argument, whose parts it cannot relate (a
     callback of several arguments is the curried chain below).  Anything
     else — including an explicit `{Bool | p(_)}`, which has no marker — is
     returned unchanged. *)
  (* The generated codomain is MARKED with the binder `Some "_"` (multi-arg
     design 2026-10-18 §9 phase 3), which a user cannot write, so an outer
     arrow can recognise a definer this function made and extend its chain:
     `k -> v -> Bool[p]` is `({$x2 : k | true}) -> ({$x : v | true}) -> {Bool |
     _ == p($x2, $x)}`, the two-argument definer.  The innermost binder stays
     `$x`, so a one-argument definer's output is what it always was (only the
     marker is new; every reader treats `Some "_"` as `None`).  An explicit
     `{Bool | _ == p(x)}` has no marker and is never extended. *)
  let marked_definer (t : ty) : (name * expr list * span) option =
    match t with
    | TyRefine (TyCon ({ txt = "Bool"; _ }, []), Some { txt = "_"; _ },
                EApp (EVar { txt = "=="; _ }, [ EVar { txt = "_"; _ }; EApp (EVar p, args, sp) ], _)) ->
      Some (p, args, sp)
    | _ -> None

  (* The marked definer at the end of a chain this function built: [cod] is
     `D2 -> … -> Dn -> <marked>` whose `p` is applied to exactly one binder per
     arrow walked.  Returns `p` and its arguments so far. *)
  let rec definer_chain (cod : ty) (depth : int) : (name * expr list) option =
    match cod with
    | TyArrow (_, c) ->
      (match marked_definer c with
       | Some (p, args, _) when List.length args = depth -> Some (p, args)
       | Some _ -> None
       | None -> definer_chain c (depth + 1))
    | _ -> None

  (* [cod] with its innermost definer's `p` applied to [x] first. *)
  let rec prepend_definer_arg (x : name) (cod : ty) : ty =
    match cod with
    | TyArrow (d, c) ->
      (match c with
       | TyRefine (b, m, EApp (eq, [ u; EApp (EVar p, args, sp) ], sp2)) when marked_definer c <> None ->
         TyArrow (d, TyRefine (b, m, EApp (eq, [ u; EApp (EVar p, EVar x :: args, sp) ], sp2)))
       | _ -> TyArrow (d, prepend_definer_arg x c))
    | t -> t

  let abstract_definer_arrow (dom : ty) (cod : ty) (pos : Lexing.position) : ty =
    (* The callback argument [dom] as a definer domain: its binder (the user's,
       else [synthetic]) and the domain carrying it. *)
    let bind_domain ?(more = 0) (p : name) (synthetic : string) (sp : span) : name * ty =
      match dom with
      | TyTuple [] ->
        error_raise
          (Printf.sprintf
             "`Bool[%s]` defines an abstract refinement from the callback's arguments, and \
              `()` is no argument to define it over."
             p.txt)
          (Some "keep : a -> Bool[p]") pos
      | TyTuple ts ->
        (* [cod] prints as the rest of the chain (`Bool[p]`, `v -> Bool[p]`):
           [show_ty] renders a definer the way it was written. *)
        let n = List.length ts + more in
        let part t = match t with TyArrow _ -> "(" ^ show_ty t ^ ")" | t -> show_ty t in
        error_raise
          (Printf.sprintf
             "A tuple domain `%s` is ONE tuple argument, so `Bool[%s]` over it cannot relate \
              its parts. A callback of %d arguments is curried: write `%s -> %s`."
             (show_ty dom) p.txt n (String.concat " -> " (List.map part ts)) (show_ty cod))
          (Some "keep : k -> v -> Bool[p]") pos
      | TyRefine (_, Some x, _) when x.txt <> "_" -> (x, dom)
      | TyRefine (_, _, _) ->
        error_raise
          "`Bool[p]` needs to name the callback's argument: write the domain as \
           `{x : T | ...}`."
          (Some "keep : ({x : Int | x > 0}) -> Bool[p]") pos
      | d ->
        let x = { p with txt = synthetic } in
        (x, TyRefine (d, Some x, ELit (LitBool true, sp)))
    in
    match cod with
    | TyRefine ((TyCon ({ txt = "Bool"; _ }, []) as b), Some { txt = "_"; _ },
                EApp (EVar p, [ EVar { txt = "_"; _ } ], sp)) ->
      let x, dom' = bind_domain p "$x" sp in
      let u = { p with txt = "_" } in
      TyArrow
        ( dom'
        , TyRefine
            (b, Some u, EApp (EVar { p with txt = "==" }, [ EVar u; EApp (EVar p, [ EVar x ], sp) ], sp)) )
    | TyArrow _ ->
      (match definer_chain cod 1 with
       | Some (p, args) ->
         let x, dom' =
           bind_domain ~more:(List.length args) p ("$x" ^ string_of_int (List.length args + 1)) p.span
         in
         if List.exists (function EVar y -> y.txt = x.txt | _ -> false) args then
           error_raise
             (Printf.sprintf
                "`Bool[%s]` relates the callback's arguments, so each needs its own name; `%s` \
                 names two of them."
                p.txt x.txt)
             (Some "keep : ({x : Int | x > 0}) -> ({y : Int | y > x}) -> Bool[p]") pos;
         TyArrow (dom', prepend_definer_arg x cod)
       | None -> TyArrow (dom, cod))
    | _ -> TyArrow (dom, cod)

  (* A replacement fix over one grammar symbol's extent. *)
  let replace_fix loc text =
    March_errors.Errors.FReplace { span = mk_span loc; text }

  (* `backoff base 25 cap 5000 jitter 25%` — the labels are parsed as ordinary
     lowercase identifiers and validated here rather than lexed as keywords.
     Reserving `cap`, `base` or `jitter` outright is not an option: `cap` is
     the capability vocabulary, and the last time a supervise-block word was
     reserved outright (`restart`) it broke stdlib/dist_supervisor.march, which
     uses it as a record field and a parameter name. See
     specs/2026-09-08-supervise-child-spec-design.md §3.

     Each entry is (label, value, had_percent). Unknown labels, duplicates,
     out-of-range values and a `%` on the wrong label are all diagnosed here,
     naming the offender, because the alternative is a "stuck here" pointing at
     the next declaration. *)
  (* Per-child trailing modifiers. A `list(child_modifier)` rather than a
     fixed sequence, so `restart transient shutdown 5000` and
     `shutdown 5000 restart transient` both parse, and a repeated label is a
     diagnostic naming the child instead of a silent last-wins. Each new field
     the child spec grows is one more constructor here and one more `option`
     to fill in below -- the property the trailing-modifier shape was chosen
     for. See specs/2026-09-08-supervise-child-spec-design.md §1. *)
  type child_modifier = CmRestart of restart_type | CmShutdown of shutdown_spec

  let mk_shutdown_word (w : string) (sp : span) : shutdown_spec =
    match w with
    | "infinity" -> ShutdownInfinity
    | "brutal"   -> ShutdownBrutal
    | other ->
      error_raise
        (Printf.sprintf "I don't recognize `shutdown %s`" other)
        (Some "`shutdown` takes a millisecond budget (`shutdown 5000`), \
               `infinity`, or `brutal`.")
        { Lexing.pos_fname = ""; pos_lnum = sp.start_line;
          pos_bol = 0; pos_cnum = sp.start_col }

  (* A misspelt strategy is a lower-case word in [restart_strategy_tok]'s
     place; name the three it can be rather than "I got stuck here". *)
  let mk_strategy_word (w : string) (sp : span) : restart_strategy =
    error_raise
      (Printf.sprintf "I don't recognize `strategy %s`" w)
      (Some "A supervise block's `strategy` is `one_for_one`, `one_for_all` \
             or `rest_for_one`.")
      { Lexing.pos_fname = ""; pos_lnum = sp.start_line;
        pos_bol = 0; pos_cnum = sp.start_col }

  let mk_child_spec (child : string) (mods : child_modifier list)
      (pos : Lexing.position) : restart_type * shutdown_spec =
    let restart = ref None and shutdown = ref None in
    let dup label =
      error_raise
        (Printf.sprintf "`%s` is given twice for child `%s`" label child)
        (Some "Each modifier may appear at most once per child.") pos
    in
    List.iter (function
        | CmRestart r  -> if !restart <> None then dup "restart" else restart := Some r
        | CmShutdown s -> if !shutdown <> None then dup "shutdown" else shutdown := Some s)
      mods;
    ((match !restart with Some r -> r | None -> Permanent),
     (match !shutdown with Some s -> s | None -> default_shutdown))

  let mk_backoff (entries : (string * int * bool) list) (pos : Lexing.position)
      : backoff_config =
    let seen = Hashtbl.create 3 in
    let bo = ref default_backoff in
    List.iter (fun (label, v, pct) ->
        if Hashtbl.mem seen label then
          error_raise
            (Printf.sprintf "`%s` is given twice in this `backoff` clause" label)
            (Some "Each of `base`, `cap` and `jitter` may appear at most once.")
            pos;
        Hashtbl.add seen label ();
        (match label with
         | "base" | "cap" ->
           if pct then
             error_raise
               (Printf.sprintf "`backoff %s` is a duration in milliseconds, not a percentage" label)
               (Some "Drop the `%` — write `base 25` or `cap 5000`.") pos;
           if v <= 0 then
             error_raise
               (Printf.sprintf "`backoff %s` must be greater than 0" label)
               (Some "A zero or negative delay would disable backoff entirely;                       omit the clause to keep the default curve.") pos;
           if label = "base" then bo := { !bo with bo_base_ms = v }
           else bo := { !bo with bo_cap_ms = v }
         | "jitter" ->
           if v < 0 || v > 100 then
             error_raise "`backoff jitter` must be between 0 and 100 percent"
               (Some "`jitter 25%` spreads each delay by +/-25%; `jitter 0%`                       disables jitter.") pos;
           bo := { !bo with bo_jitter_pct = v }
         | other ->
           error_raise
             (Printf.sprintf "I don't recognize `%s` as a `backoff` option" other)
             (Some "`backoff` takes `base <ms>`, `cap <ms>` and `jitter <n>%`,                     in any order, e.g. `backoff base 25 cap 5000 jitter 25%`.")
             pos)) entries;
    if !bo.bo_cap_ms < !bo.bo_base_ms then
      error_raise "`backoff cap` is smaller than `backoff base`"
        (Some "The cap is the ceiling the doubling saturates at, so it cannot                be below the first delay.") pos;
    !bo

  (* Desugar a string interpolation into a `++` chain + to_string calls:
       prefix ++ to_string(e1) ++ s1 ++ to_string(e2) ++ s2 ++ ...
     where to_string is the polymorphic builtin, spelled [Ast.interp_to_string]
     ("$to_string") so a `to_string` the program binds (a glob import of Json,
     Toml or Yaml; a module's own fn) cannot capture the interpolation.

     A left-deep `++` chain re-copies the growing prefix at every link, which
     would be O(k^2) for k parts — but desugar collapses chains of 3+ into
     three-way concats (lib/desugar/desugar.ml, fold_concat3), so the emitted
     chain costs ceil((k-1)/2) allocations and no intermediate list.

     This deliberately emits ONE shape.  An earlier version emitted
     `string_join` over a cons list past a part-count threshold, which was a
     win against a raw `++` chain but is a LOSS against concat3 folding: the
     list costs a cons cell per part.  Measured on current main, 7 segments at
     2M iterations — `string_join` 519ms (1 string + 8 cons cells per
     iteration) against concat3 folding at 287ms (3 strings, no cons cells).
     Interpolation was 1.8x slower than writing the identical thing with `++`.

     Emitting one shape also removes a standing hazard: the formatter
     reconstructs `"${...}"` source from this AST (lib/format/format.ml,
     try_collect_interp) and the ~H sigil lowering decomposes it part-wise
     (lib/desugar/desugar.ml, decompose_concat).  Every extra shape has to be
     taught to both, and twice now a missing case there silently disabled HTML
     auto-escaping — a failure that fails OPEN. *)
  let desugar_interp prefix parts sp =
    let to_s e = EApp (EVar { txt = interp_to_string; span = sp }, [e], sp) in
    let cat a b = EApp (EVar { txt = "++"; span = sp }, [a; b], sp) in
    List.fold_left (fun acc (e, seg) ->
        let with_e = cat acc (to_s e) in
        if seg = "" then with_e
        else cat with_e (ELit (LitString seg, sp))
      ) prefix parts

  (** Join a dotted module path into a single name, e.g. [A; B; C] → "A.B.C".
      Used for `mod A.B.C do ... end` declarations. *)
  let join_mod_path names =
    match names with
    | [] -> assert false
    | [n] -> n
    | first :: _ ->
      let txt = String.concat "." (List.map (fun (n : name) -> n.txt) names) in
      { txt; span = first.span }

  (** Group consecutive fn clauses with the same name into a single DFn.

      Clauses must be adjacent (B14): the merger below keys on the function
      NAME only and merges only ADJACENT same-name clauses, so a same-name
      group reappearing later at the same level (interleaved with another
      decl) would leave the earlier group silently shadowed/unreachable.
      The validation pass after grouping rejects that with a positioned
      error. The check deliberately uses the same name-only key as the
      merger: same-name different-arity fns are not separate functions in
      March — adjacent ones merge into one multi-head def — so a repeated
      name at one level is always an adjacency mistake. *)
  let group_fn_clauses (decls : decl list) : decl list =
    let rec go acc = function
      | [] -> List.rev acc
      | DFn (def, span) :: rest ->
        let name = def.fn_name.txt in
        let ret = def.fn_ret_ty in
        let vis = def.fn_vis in
        let clauses = def.fn_clauses in
        (* A `needs` bound, like a return type, may be written on any one
           clause; two clauses declaring DIFFERENT bounds is an error rather
           than a silent pick. *)
        let merge_needs (a : ((name list * string option) list * span) option) b =
          match a, b with
          | Some (pa, _), Some (pb, sb) ->
            let paths ps =
              List.map (fun (p, sc) -> (List.map (fun (n : name) -> n.txt) p, sc)) ps in
            if paths pa <> paths pb then
              error_raise
                (Printf.sprintf
                   "clauses of `%s` declare different `needs` bounds" name)
                (Some "Write the bound on one clause, or the same bound on each.")
                { Lexing.pos_fname = sb.file; pos_lnum = sb.start_line;
                  pos_bol = 0; pos_cnum = sb.start_col };
            a
          | Some _, None -> a
          | None, _ -> b
        in
        let rec collect_same ret_acc needs_acc clauses_acc = function
          | DFn (d, _) :: rest' when d.fn_name.txt = name ->
            let r = match ret_acc with Some _ -> ret_acc | None -> d.fn_ret_ty in
            collect_same r (merge_needs needs_acc d.fn_needs) (clauses_acc @ d.fn_clauses) rest'
          | rest' -> (ret_acc, needs_acc, clauses_acc, rest')
        in
        let (final_ret, final_needs, all_clauses, rest') =
          collect_same ret def.fn_needs clauses rest in
        go (DFn ({ fn_name = def.fn_name; fn_vis = vis; fn_doc = def.fn_doc; fn_attrs = def.fn_attrs; fn_ret_ty = final_ret; fn_clauses = all_clauses; fn_bounds = def.fn_bounds; fn_attr_args = def.fn_attr_args; fn_needs = final_needs }, span) :: acc) rest'
      | d :: rest -> go (d :: acc) rest
    in
    let grouped = go [] decls in
    (* Validation: a DFn name occurring twice in the grouped output means
       the clause groups were non-adjacent at this level. *)
    let seen : (string, span) Hashtbl.t = Hashtbl.create 8 in
    List.iter (fun d ->
        match d with
        | DFn (def, span) ->
          let name = def.fn_name.txt in
          (match Hashtbl.find_opt seen name with
           | Some first_span ->
             let pos = { Lexing.pos_fname = span.file;
                         pos_lnum = span.start_line;
                         pos_bol  = 0;
                         pos_cnum = span.start_col } in
             error_raise
               (Printf.sprintf
                  "clauses of `%s` must be adjacent; earlier clauses at line %d \
                   would be silently unreachable"
                  name first_span.start_line)
               (Some (Printf.sprintf
                        "Move the clauses next to each other:\n\
                         fn %s(...) do ... end\n\
                         fn %s(...) do ... end"
                        name name))
               pos
           | None -> Hashtbl.add seen name span)
        | _ -> ()) grouped;
    grouped

  (** Build a lambda from a pattern and body for comprehension desugaring.
      PatVar names become a simple named param.
      All other patterns wrap in a match. *)
  let mk_comp_lambda pat body sp =
    match pat with
    | PatVar name ->
      ELam ([{ param_name = name; param_ty = None; param_lin = Unrestricted }], body, sp)
    | _ ->
      let arg = { txt = "__celem"; span = sp } in
      let br = { branch_pat = pat; branch_guard = None; branch_body = body } in
      ELam (
        [{ param_name = arg; param_ty = None; param_lin = Unrestricted }],
        EMatch (EVar arg, [br], sp),
        sp)

  (** [x * 2 for x in xs]         → List.map(xs, fn x -> x * 2)
      [x * 2 for x in xs, x > 3]  → List.map(List.filter(xs, fn x -> x > 3), fn x -> x * 2) *)
  let desugar_list_comp body pat src pred_opt sp =
    let map_lam    = mk_comp_lambda pat body sp in
    let mk_var txt = EVar { txt; span = sp } in
    let source = match pred_opt with
      | None -> src
      | Some pred ->
        let filter_lam = mk_comp_lambda pat pred sp in
        EApp (mk_var "List.filter", [src; filter_lam], sp)
    in
    EApp (mk_var "List.map", [source; map_lam], sp)

  (** Right-fold a flat block list into nested [ELetQ]/[ELetStar] continuations.
      [let? p = e; rest...] becomes [ELetQ(p, e, fold_letq rest sp, sp)], and
      likewise [let* p = e; rest...] becomes [ELetStar(p, e, fold_letq rest sp, sp)]
      -- both binder forms share this fold since they have the same
      (pattern, rhs, continuation, span) shape and a block may freely mix them.
      Non-binder expressions are collected into [EBlock] as before.
      A binder as the very last expression produces e.g. [ELetQ(p, e, EBlock([], sp), sp)];
      the typechecker flags the empty continuation with a clear error. *)
  let rec fold_letq es sp =
    match es with
    | [] -> EBlock ([], sp)
    | [ e ] -> e
    | ELetQ (p, result, _, lsp) :: rest ->
        ELetQ (p, result, fold_letq rest sp, lsp)
    | ELetStar (p, result, _, lsp) :: rest ->
        ELetStar (p, result, fold_letq rest sp, lsp)
    | e :: rest ->
        (match fold_letq rest sp with
         | EBlock (inner, bsp) -> EBlock (e :: inner, bsp)
         | other               -> EBlock ([e; other], sp))

  (** Build nested EMatch for a `with` expression.
      with Ok(a) <- e1, Ok(b) <- e2 do body else Err(x) -> h end
      → match e1 do Ok(a) -> match e2 do Ok(b) -> body | Err(x) -> h end | Err(x) -> h end *)
  let rec build_with bindings body else_arms sp =
    match bindings with
    | [] -> body
    | (pat, e) :: rest ->
      let inner = build_with rest body else_arms sp in
      let ok_br = { branch_pat = pat; branch_guard = None; branch_body = inner } in
      EMatch (e, ok_br :: else_arms, sp)

(* `a -> b -> c needs S` is `a -> (b -> c needs S)`: a set binds to the
   nearest arrow (design §4.1).  On a type that is not an arrow it is the
   value's own set: `(Client needs S)`. *)
let rec attach_needs (t : ty) (es : needs_elem list) : ty =
  match t with
  | TyArrow (a, (TyArrow _ as r)) -> TyArrow (a, attach_needs r es)
  | t -> TyNeeds (t, es)

(* `affine scoped H` means `scoped affine H`: keep `scoped` outermost. *)
let scoped_outside lin (t : ty) : ty =
  match t with
  | TyScoped u -> TyScoped (TyLinear (lin, u))
  | t -> TyLinear (lin, t)

(* The two halves of a parsed function clause: its capabilities (a run-time
   limit, as before), and its capture variables (ocap phase 8c), which ride in
   the attributes as "needs_var:<name>" ([Ast.needs_vars_of_attrs]). *)
let needs_caps nc = Option.bind nc fst
let needs_var_attrs nc =
  match nc with Some (_, vs) -> List.map (fun v -> "needs_var:" ^ v) vs | None -> []
%}

%token <int> INT
%token <float> FLOAT
%token <string> STRING
%token <bool> BOOL
%token <string> ATOM
%token <string> LOWER_IDENT
%token <string> UPPER_IDENT
%token FN LET DO END IF THEN ELSE MATCH WITH WHEN RESTRICT MOCK
(* Minted by the token filter only, for the D4 pitfall productions:
   `module Name` (MODULE_KW) and `elif`/`elsif` (ELIF). Neither is a
   lexer keyword, so both words stay usable as identifiers. *)
%token MODULE_KW ELIF
%token TYPE MOD ACTOR ON SEND SPAWN
%token STATE INIT INIT_PAREN PROTOCOL LOOP
%token LINEAR AFFINE SCOPED
%token INTERFACE IMPL SIG EXTERN AS USE NEEDS ROLE REQUIRES PROOFCAP ALWAYSLINEAR ALWAYSAFFINE TAG TRANSITIONS VIA CAP_NO_PANIC CAP_PURE CAP_NO_EXTERN CAP_DETERMINISTIC CAP_NO_ALLOC CAP_VERIFIED CAP_TOTAL
%token IMPORT ALIAS ONLY EXCEPT PFN PTYPE DERIVE SATISFY FOR IN OPAQUE GETS DSLASH
%token RESOURCE
%token APP ON_START ON_STOP
%token CHOOSE BY OFFER
%token TEST DESCRIBE ASSERT SETUP SETUP_ALL
%token CALC REVEAL FORALL EXISTS GHOST ENSURES
%token DBG DOC
%token <string> SIGIL_PREFIX
%token SUPERVISE STRATEGY MAX_RESTARTS WITHIN
%token ONE_FOR_ONE ONE_FOR_ALL REST_FOR_ONE
%token RESTART PERMANENT TRANSIENT TEMPORARY
%token BACKOFF SHUTDOWN
%token MAY ORWORD
%token <string> INTERP_START
%token <string> INTERP_MID
%token <string> INTERP_END
%token LPAREN RPAREN LBRACE RBRACE LBRACKET RBRACKET
(* [LPAREN_STMT] is a `(` that opens a NEW statement: the token filter emits it
   in place of [LPAREN] when a newline separates the `(` from a value-ending
   token (grammar §7.3 — `f(1)⏎(g(2))` is two statements, not a curried call).
   It is accepted only by the group/tuple/unit rules in [expr_atom], never by
   the call rule, so a `(`-led line can no longer be glommed onto the previous
   line's trailing expression as an argument list. *)
%token LPAREN_STMT
%token AT INVARIANT
%token ARROW PIPE_ARROW
%token EQUALS COLON COMMA PIPE DOT DOTDOT
%token PLUSPLUS PLUS MINUS STAR SLASH PERCENT
%token PLUSDOT MINUSDOT STARDOT SLASHDOT
%token LT GT EQEQ NEQ LEQ GEQ
%token AND OR BANG
%token UNDERSCORE QUESTION
%token NL
%token EOF

(* Precedence declarations. Listed lowest to highest.
   Virtual tokens (prec_hole, prec_atom, prec_app) are never emitted by
   the lexer; they exist solely to annotate grammar rules with %prec so
   that menhir can resolve shift/reduce conflicts explicitly rather than
   arbitrarily.
     prec_hole: bare ? hole; below LOWER_IDENT so ?foo shifts the ident.
     prec_atom: bare UPPER_IDENT or ATOM; below LPAREN so Foo() shifts (.
     prec_app:  expr_field pass-through; below LPAREN so f() shifts (. *)
(* `assert assert p by h`: the inner assert takes the `by` (shift). *)
%nonassoc prec_assert
%nonassoc BY
%nonassoc prec_hole
%nonassoc LOWER_IDENT
%nonassoc prec_atom
%nonassoc EQEQ NEQ LT GT LEQ GEQ
%left     MINUS
%nonassoc prec_app
%nonassoc LPAREN

%start <March_ast.Ast.module_> module_
%start <March_ast.Ast.expr> expr_eof
%start <March_ast.Ast.repl_input> repl_input
%start <March_ast.Ast.repl_input list> repl_sequence
%start <March_ast.Ast.ty> ty_eof

%%

(* ---- Module ---- *)

module_:
  | MOD; path = upper_dot_path; DO; decls = decl_list_r; END; EOF
    { let name = join_mod_path path in
      { mod_name = name; mod_decls = group_fn_clauses decls } }
  (* A complete top-level `mod ... end` followed by anything other than EOF.
     March files hold exactly one top-level module; sibling top-level
     declarations (functions, types, …) are not allowed — they must live
     inside the module.  Give a precise diagnostic instead of menhir's
     generic "I got stuck here". *)
  | MOD; _path = upper_dot_path; DO; _decls = decl_list_r; END; error
    { error_raise
        "A file may have only one top-level `mod`; \
         everything else must live inside it."
        (Some "mod Name do\n    fn helper() do ... end\n    fn main() do ... end\nend")
        $startpos($6) }
  | MOD; _n = upper_dot_path; error
    { error_raise
        "I was expecting `do` to start the module body here:"
        (Some "mod Name do\n    ...\nend")
        $startpos($3) }
  | MODULE_KW; error
    { error_raise ~code:March_errors.Code.module_keyword
        ~fix:(replace_fix $loc($1) "mod")
        "`module` is spelled `mod` in March:"
        (Some "mod Name do\n    ...\nend")
        $startpos($1) }
  | error
    { error_raise
        "March programs must start with a module declaration:"
        (Some "mod Main do\n    fn main() do\n        ...\n    end\nend")
        $startpos($1) }

(** Recoverable declaration list.  On error, collects the diagnostic and
    skips tokens (via Menhir's default error-recovery token-dropping)
    until the parser can shift a sync token that starts a new declaration
    (FN, PFN, TYPE, PTYPE, LET, MOD, etc.) or END/EOF to close the block.
    Capped at 20 errors to suppress cascading noise. *)
decl_list_r:
  | { [] }
  | ds = decl_list_r; d = decl { ds @ [d] }
  | ds = decl_list_r; error
    { ignore ds;
      error_raise "Parse error in declaration" None $startpos($2) }

(* ---- Declarations ---- *)

(* An attribute is its name (or `name:value` for a one-identifier payload)
   plus an expression payload for proof attributes that take one.  The
   bracketed payload is parsed as an expression list (termination design
   §2.1): a single bare identifier keeps today's `name:value` string, so
   `@[no_alloc(warn)]` and friends are unchanged; `decreases` always keeps
   its expressions (and the plain name `decreases`); `deprecated` keeps its
   one string literal, the message, the same way, and so does
   `stdlib_internal` when given one (its hint); any other attribute with a
   non-identifier payload is a parse error naming it. *)
fn_attr:
  | AT; LBRACKET; name = LOWER_IDENT; RBRACKET
      { if name = "deprecated" then
          error_raise deprecated_form_msg deprecated_form_hint $startpos($1)
        else (name, []) }
  | AT; name = LOWER_IDENT; LPAREN; value = LOWER_IDENT; RPAREN { (name ^ ":" ^ value, []) }
  | AT; LBRACKET; name = LOWER_IDENT; LPAREN; args = separated_nonempty_list(COMMA, expr); RPAREN; RBRACKET
      { if name = "decreases" then (name, args)
        else if name = "local_delivery" then
          (match args with
           | [_] -> (name, args)
           | _ -> error_raise "`@[local_delivery(...)]` takes one expected result expression." None $startpos(args))
        else if name = "deprecated" then
          (* The message is the one string literal; it stays an expression
             payload, like `decreases`, so the formatter prints it back. *)
          (match args with
           | [ ELit (LitString _, _) ] -> (name, args)
           | _ -> error_raise deprecated_form_msg deprecated_form_hint $startpos($1))
        else if name = "stdlib_internal"
             && (match args with [ ELit (LitString _, _) ] -> true | _ -> false) then
          (* `@[stdlib_internal("use `ClusterNode`")]`: the optional string
             says where user code should go instead (the gate's message). *)
          (name, args)
        else
          match args with
          | [ EVar v ] when not (String.contains v.txt '.') -> (name ^ ":" ^ v.txt, [])
          | _ ->
            error_raise
              (Printf.sprintf
                 "`@[%s(...)]` takes a single name as its argument." name)
              None $startpos(args) }
  (* `transient` is a KEYWORD (a supervisor restart type), so it never reaches
     the LOWER_IDENT rules above.  @[no_alloc(transient)] is the one attribute
     payload that collides with one; spell it out rather than un-reserving the
     keyword, which would change supervisor child specs. *)
  | AT; name = LOWER_IDENT; LPAREN; TRANSIENT; RPAREN { (name ^ ":transient", []) }
  | AT; LBRACKET; name = LOWER_IDENT; LPAREN; TRANSIENT; RPAREN; RBRACKET
      { (name ^ ":transient", []) }
  (* `opaque` is a KEYWORD too (`opaque type`), so `@[opaque]` (reflection
     design §2.5: keep a function's body out of the logic) needs its own
     production, exactly like `transient` above. *)
  | AT; LBRACKET; OPAQUE; RBRACKET { ("opaque", []) }
  (* `@[reflect(fuel: N)]` (reflection design §3.8, F15): the one labelled
     attribute payload.  An INT cannot start a type, so `name : INT` is not
     read as an annotation. *)
  | AT; LBRACKET; name = LOWER_IDENT; LPAREN; key = LOWER_IDENT; COLON; n = INT; RPAREN; RBRACKET
      { if name = "reflect" && key = "fuel" then ("reflect:fuel:" ^ string_of_int n, [])
        else
          error_raise
            (Printf.sprintf
               "`@[%s(%s: ...)]`: only `@[reflect(fuel: N)]` takes a labelled argument." name key)
            None $startpos(key) }

decl:
  (* `module Name do` (D4): the token filter mints MODULE_KW for `module`
     followed by an upper-case name, so the slip is named and fixed instead
     of surfacing as a generic declaration error. *)
  | MODULE_KW; error
    { error_raise ~code:March_errors.Code.module_keyword
        ~fix:(replace_fix $loc($1) "mod")
        "`module` is spelled `mod` in March:"
        (Some "mod Name do\n    ...\nend")
        $startpos($1) }
  (* `doc` attaches to FUNCTIONS only: [fn_doc] is a field of the function
     definition record, and neither [DType] nor [DProofCap] has a doc slot to
     put a string in.  Without these rules a `doc` before a `type` or a
     `proof cap` is a bare parse error whose caret lands on the NEXT token (the
     `type` keyword) under the generic "I got stuck here", pointing at a
     declaration that is perfectly well-formed and saying nothing about the
     `doc` that actually caused it.  In a stdlib file that used to be worse
     still -- the module was dropped and the user saw `Unknown module` (see
     bin/toolchain.ml).  Say where `doc` goes instead.

     Rejecting rather than accepting is deliberate: accepting would mean adding
     a doc field to [DType]/[DProofCap] and threading it through desugar,
     typecheck, doc generation and LSP hover -- a cross-cutting AST change with
     its own design questions, not a diagnostic fix.

     These match the declaration's KEYWORD only, never the whole nonterminal.
     Spelling them `DOC STRING type_decl` instead costs 11 shift/reduce
     conflicts in a grammar that currently has zero; erroring on the keyword
     needs no lookahead past it, since we raise rather than reduce. *)
  | DOC; STRING; TYPE
    { error_raise doc_not_on_decl_msg (doc_not_on_decl_hint "Type declarations")
        $startpos($1) }
  | DOC; STRING; PTYPE
    { error_raise doc_not_on_decl_msg (doc_not_on_decl_hint "Type declarations")
        $startpos($1) }
  | DOC; STRING; OPAQUE
    { error_raise doc_not_on_decl_msg (doc_not_on_decl_hint "Type declarations")
        $startpos($1) }
  | DOC; STRING; PROOFCAP
    { error_raise doc_not_on_decl_msg (doc_not_on_decl_hint "`proof cap` declarations")
        $startpos($1) }
  | DOC; s = STRING; d = fn_decl
    { match d with
      | DFn (def, span) -> DFn ({ def with fn_doc = Some s }, span)
      | d -> d }
  (* A documented function may ALSO carry attributes.  Without this rule the
     two are mutually exclusive in either order, which `forge fix --contracts`
     walks straight into: it inserts `@[no_alloc]` on the line above the
     declaration, and on a documented function that line sits between the
     `doc` and the `fn` — unparseable.  Attribute validation is the same as
     the attributes-only rule below; see it for the payload check. *)
  | DOC; s = STRING; attrs_args = nonempty_list(fn_attr); d = fn_decl
    { let attrs = List.map fst attrs_args in
      List.iter (fun a ->
          if String.length a > 9 && String.sub a 0 9 = "no_alloc:"
             && a <> "no_alloc:warn" && a <> "no_alloc:assume"
             && a <> "no_alloc:transient" then
            error_raise
              (Printf.sprintf
                 "I don't recognize `@[no_alloc(%s)]` \xe2\x80\x94 the forms are `@[no_alloc]`, `@[no_alloc(warn)]`, `@[no_alloc(transient)]`, and `@[no_alloc(assume)]`."
                 (String.sub a 9 (String.length a - 9)))
              None $startpos(attrs_args)) attrs;
      match d with
      | DFn (def, span) ->
        DFn ({ def with fn_doc = Some s; fn_attrs = attrs @ def.fn_attrs; fn_attr_args = attr_args_of attrs_args }, span)
      | d -> d }
  | attrs_args = nonempty_list(fn_attr); d = fn_decl
    { let attrs = List.map fst attrs_args in
      (* @[no_alloc] takes exactly three payloads; anything else is a typo, not
         a silently-ignored attribute (see lib/tir/alloc_contract.ml). *)
      List.iter (fun a ->
          if String.length a > 9 && String.sub a 0 9 = "no_alloc:"
             && a <> "no_alloc:warn" && a <> "no_alloc:assume"
             && a <> "no_alloc:transient" then
            error_raise
              (Printf.sprintf
                 "I don't recognize `@[no_alloc(%s)]` \xe2\x80\x94 the forms are `@[no_alloc]`, `@[no_alloc(warn)]`, `@[no_alloc(transient)]`, and `@[no_alloc(assume)]`."
                 (String.sub a 9 (String.length a - 9)))
              None $startpos(attrs_args)) attrs;
      match d with
      | DFn (def, span) -> DFn ({ def with fn_attrs = attrs @ def.fn_attrs; fn_attr_args = attr_args_of attrs_args }, span)
      | d -> d }
  (* Attributes go on functions (and the few actor and protocol ones below).
     `@[deprecated("...")]` is the one a reader will try on a type or a module
     too, and without these rules that is a bare "this `mod` has no matching
     `end`" pointing at line 1.  Like the `doc` rules above, they match the
     KEYWORD only and raise, so they add no conflict. *)
  | attrs = nonempty_list(fn_attr); TYPE
    { ignore attrs; error_raise attr_not_on_decl_msg (attr_not_on_decl_hint "a type") $startpos($2) }
  | attrs = nonempty_list(fn_attr); PTYPE
    { ignore attrs; error_raise attr_not_on_decl_msg (attr_not_on_decl_hint "a type") $startpos($2) }
  | attrs = nonempty_list(fn_attr); OPAQUE
    { ignore attrs; error_raise attr_not_on_decl_msg (attr_not_on_decl_hint "a type") $startpos($2) }
  | attrs = nonempty_list(fn_attr); MOD
    { ignore attrs; error_raise attr_not_on_decl_msg (attr_not_on_decl_hint "a module") $startpos($2) }
  | attrs = nonempty_list(fn_attr); d = protocol_decl
    { let attrs = List.map fst attrs in (* The one protocol attribute is `@[endpoints]`: generate typed session
         endpoints over the `Session` capability for every role
         (lib/desugar/desugar_endpoints.ml).  Anything else is rejected here
         rather than ignored, for the same reason `@[no_alloc]` is checked on
         actors below: a silently-dropped attribute looks like it worked. *)
      List.iter (fun a ->
          if a <> "endpoints" then
            error_raise
              (Printf.sprintf
                 "`@[%s]` is not a protocol attribute. The only one is `@[endpoints]`, \
                  which generates typed endpoints for every role of the protocol." a)
              None $startpos(attrs)) attrs;
      match d with
      | DProtocol (name, pdef, span) ->
        DProtocol (name, { pdef with proto_attrs = attrs }, span)
      | d -> d }
  | attrs = nonempty_list(fn_attr); d = actor_decl
    { let attrs = List.map fst attrs in if List.exists (fun a -> a = "no_alloc"
                        || (String.length a > 9 && String.sub a 0 9 = "no_alloc:")) attrs then
        error_raise "`@[no_alloc]` only applies to `fn` and `pfn` declarations, not to actors." None $startpos(attrs);
      (* `@[deprecated("...")]` marks functions only.  It used to be accepted
         here and dropped, so a use of the actor warned about nothing. *)
      if List.mem "deprecated" attrs then
        error_raise "`@[deprecated(\"...\")]` goes before a `fn` or `pfn`; an actor does not take it."
          (attr_not_on_decl_hint "an actor") $startpos(attrs);
      let compat = List.fold_left (fun acc a ->
          let n = String.length a in
          if n > 7 && String.sub a 0 7 = "compat:" then String.sub a 7 (n - 7) else acc
        ) "full" attrs in
      (* `@[remote]`: generate the receiver-side dispatch for the actor's typed
         remote messages (lib/desugar/desugar_remote.ml). *)
      let remote = List.mem "remote" attrs in
      let internal = List.mem "stdlib_internal" attrs in
      match d with
      | DActor (vis, name, adef, span) -> DActor (vis, name, { adef with actor_compat = compat; actor_remote = remote; actor_internal = internal }, span)
      | d -> d }
  | AT; INVARIANT; LPAREN; inv = expr; RPAREN; d = actor_decl
    { match d with
      | DActor (vis, name, adef, span) ->
        DActor (vis, name, { adef with actor_invariant = Some inv }, span)
      | d -> d }
  | AT; INVARIANT; LPAREN; inv = expr; RPAREN; attrs = nonempty_list(fn_attr); d = actor_decl
    { let attrs = List.map fst attrs in if List.exists (fun a -> a = "no_alloc"
                        || (String.length a > 9 && String.sub a 0 9 = "no_alloc:")) attrs then
        error_raise "`@[no_alloc]` only applies to `fn` and `pfn` declarations, not to actors." None $startpos(attrs);
      (* `@[deprecated("...")]` marks functions only.  It used to be accepted
         here and dropped, so a use of the actor warned about nothing. *)
      if List.mem "deprecated" attrs then
        error_raise "`@[deprecated(\"...\")]` goes before a `fn` or `pfn`; an actor does not take it."
          (attr_not_on_decl_hint "an actor") $startpos(attrs);
      let compat = List.fold_left (fun acc a ->
          let n = String.length a in
          if n > 7 && String.sub a 0 7 = "compat:" then String.sub a 7 (n - 7) else acc
        ) "full" attrs in
      match d with
      | DActor (vis, name, adef, span) ->
        (* The same attributes as the attribute-only rule above, `@[remote]`
           included: this rule used to drop it, so `@invariant(...)
           @[remote] actor` generated no remote dispatch. *)
        DActor (vis, name, { adef with actor_invariant = Some inv; actor_compat = compat;
                                       actor_remote = List.mem "remote" attrs;
                                       actor_internal = List.mem "stdlib_internal" attrs }, span)
      | d -> d }
  | d = fn_decl        { d }
  | d = let_decl       { d }
  | d = type_decl      { d }
  | d = actor_decl     { d }
  | d = interface_decl { d }
  | d = impl_decl      { d }
  | d = sig_decl       { d }
  | d = extern_decl    { d }
  | d = resource_decl  { d }
  | d = mod_decl       { d }
  | d = use_decl       { d }
  | d = import_decl    { d }
  | d = alias_decl_rule { d }
  | d = protocol_decl  { d }
  | d = needs_decl     { d }
  | d = proof_cap_decl         { d }
  | d = cap_no_panic_decl      { d }
  | d = cap_pure_decl          { d }
  | d = cap_no_extern_decl     { d }
  | d = cap_deterministic_decl { d }
  | d = cap_no_alloc_decl      { d }
  | d = cap_verified_decl      { d }
  | d = cap_total_decl         { d }
  | d = transitions_decl       { d }
  | d = app_decl          { d }
  | d = derive_decl    { d }
  | d = satisfy_decl   { d }
  | d = test_decl      { d }
  | d = describe_decl  { d }
  | d = setup_decl     { d }
  | d = setup_all_decl { d }

(** Each fn clause is parsed as its own DFn with a single clause.
    The group_fn_clauses pass merges consecutive same-name clauses. *)
fn_bound_param:
  | name = lower_name; COLON; t = ty { (name, t) }

(* The name a `fn`/`pfn` DECLARES.  `send` is a keyword (the actor primitive
   `send(pid, msg)` is its own expression form), but a module may still define
   a function called `send` -- reached only qualified, `Node.send(...)`, which
   `expr_field` already admits for `Chan.send`.  The bare call form stays the
   actor primitive, so nothing a program already says changes meaning. *)
fn_decl_name:
  | n = lower_name { n }
  | SEND           { mk_name "send" $loc }

fn_decl:
  (* `ghost fn` / `ghost pfn` (specs/lang/lemmas.md, Ghost code): a function
     that exists only for proofs, reflected and never compiled. *)
  | GHOST; d = fn_decl
    { match d with
      | DFn (def, span) -> DFn ({ def with fn_attrs = "ghost" :: def.fn_attrs }, span)
      | d -> d }
  | FN; name = fn_decl_name; _lp = LPAREN; params = separated_list(COMMA, fn_param); _rp = RPAREN;
    ret = option(ret_annot); nc = option(fn_needs_clause); guard = option(when_guard);
    DO; body = block_body; END
    { DFn ({ fn_name = name;
             fn_vis = Public;
             fn_doc = None;
             fn_attrs = needs_var_attrs nc;
             fn_ret_ty = ret;
             fn_clauses = [{ fc_params = params;
                             fc_guard = guard;
                             fc_body = body;
                             fc_span = mk_span ($loc);
                             fc_params_span =
                               mk_span ($startpos(_lp), $endpos(_rp)) }];
             fn_bounds = []; fn_attr_args = []; fn_needs = needs_caps nc },
           mk_span ($loc)) }
  | FN; name = fn_decl_name;
    LBRACKET; bounds = separated_nonempty_list(COMMA, fn_bound_param); RBRACKET;
    _lp = LPAREN; params = separated_list(COMMA, fn_param); _rp = RPAREN;
    ret = option(ret_annot); nc = option(fn_needs_clause); guard = option(when_guard);
    DO; body = block_body; END
    { DFn ({ fn_name = name;
             fn_vis = Public;
             fn_doc = None;
             fn_attrs = needs_var_attrs nc;
             fn_ret_ty = ret;
             fn_clauses = [{ fc_params = params;
                             fc_guard = guard;
                             fc_body = body;
                             fc_span = mk_span ($loc);
                             fc_params_span =
                               mk_span ($startpos(_lp), $endpos(_rp)) }];
             fn_bounds = bounds; fn_attr_args = []; fn_needs = needs_caps nc },
           mk_span ($loc)) }
  | PFN; name = fn_decl_name; _lp = LPAREN; params = separated_list(COMMA, fn_param); _rp = RPAREN;
    ret = option(ret_annot); nc = option(fn_needs_clause); guard = option(when_guard);
    DO; body = block_body; END
    { DFn ({ fn_name = name;
             fn_vis = Private;
             fn_doc = None;
             fn_attrs = needs_var_attrs nc;
             fn_ret_ty = ret;
             fn_clauses = [{ fc_params = params;
                             fc_guard = guard;
                             fc_body = body;
                             fc_span = mk_span ($loc);
                             fc_params_span =
                               mk_span ($startpos(_lp), $endpos(_rp)) }];
             fn_bounds = []; fn_attr_args = []; fn_needs = needs_caps nc },
           mk_span ($loc)) }
  | PFN; name = fn_decl_name;
    LBRACKET; bounds = separated_nonempty_list(COMMA, fn_bound_param); RBRACKET;
    _lp = LPAREN; params = separated_list(COMMA, fn_param); _rp = RPAREN;
    ret = option(ret_annot); nc = option(fn_needs_clause); guard = option(when_guard);
    DO; body = block_body; END
    { DFn ({ fn_name = name;
             fn_vis = Private;
             fn_doc = None;
             fn_attrs = needs_var_attrs nc;
             fn_ret_ty = ret;
             fn_clauses = [{ fc_params = params;
                             fc_guard = guard;
                             fc_body = body;
                             fc_span = mk_span ($loc);
                             fc_params_span =
                               mk_span ($startpos(_lp), $endpos(_rp)) }];
             fn_bounds = bounds; fn_attr_args = []; fn_needs = needs_caps nc },
           mk_span ($loc)) }
  | FN; _n = fn_decl_name; LPAREN; _ps = separated_list(COMMA, fn_param); RPAREN; error
    { error_raise
        "I was expecting `do` to start the function body here:"
        (Some "fn name(params) do\n    body\nend")
        $startpos($6) }
  | PFN; _n = fn_decl_name; LPAREN; _ps = separated_list(COMMA, fn_param); RPAREN; error
    { error_raise
        "I was expecting `do` to start the function body here:"
        (Some "pfn name(params) do\n    body\nend")
        $startpos($6) }

when_guard:
  | WHEN; e = expr { e }

(** Function parameters: can be patterns (for head matching) or named params. *)
fn_param:
  | p = pattern { FPPat p }
  | name = soft_lower_name; COLON; t = ty_needs
    { FPNamed { param_name = name; param_ty = Some t; param_lin = Unrestricted } }
  | LINEAR; name = soft_lower_name; COLON; t = ty_needs
    { FPNamed { param_name = name; param_ty = Some t; param_lin = Linear } }
  | AFFINE; name = soft_lower_name; COLON; t = ty_needs
    { FPNamed { param_name = name; param_ty = Some t; param_lin = Affine } }
  | GHOST; name = soft_lower_name; COLON; t = ty_needs
    { FPNamed { param_name = name; param_ty = Some t; param_lin = Ghost } }
  | name = soft_lower_name; DSLASH; default_e = expr
    { FPDefault ({ param_name = name; param_ty = None; param_lin = Unrestricted }, default_e) }
  | name = soft_lower_name; COLON; t = ty_needs; DSLASH; default_e = expr
    { FPDefault ({ param_name = name; param_ty = Some t; param_lin = Unrestricted }, default_e) }

let_decl:
  | LET; p = simple_pattern; ty = option(type_annot); EQUALS; e = expr
    { DLet (Public, { bind_pat = p; bind_ty = ty; bind_lin = Unrestricted; bind_expr = e },
            mk_span ($loc)) }
  | LET; _p = simple_pattern; _ty = option(type_annot); error
    { error_raise
        "I was expecting `=` in the let binding here:"
        (Some "let name = expr")
        $startpos($4) }

type_decl:
  (* opaque type: type name public, constructors private to module *)
  | OPAQUE; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    variants = separated_nonempty_list(PIPE, variant)
    { let tps = plain_tparams tparams in
      let private_variants = List.map (fun v -> { v with var_vis = Private }) variants in
      DType (Public, name, tps, TDVariant private_variants, mk_span ($loc)) }
  | OPAQUE; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; fields = separated_list(COMMA, field); RBRACE
    { let tps = plain_tparams tparams in
      DType (Public, name, tps, TDRecord fields, mk_span ($loc)) }
  | TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    variants = separated_nonempty_list(PIPE, variant)
    { let tps = plain_tparams tparams in
      DType (Public, name, tps, TDVariant variants, mk_span ($loc)) }
  | TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; fields = separated_list(COMMA, field); RBRACE
    { let tps = plain_tparams tparams in
      DType (Public, name, tps, TDRecord fields, mk_span ($loc)) }
  | PTYPE; name = upper_name; tparams = option(type_params); EQUALS;
    variants = separated_nonempty_list(PIPE, variant)
    { let tps = plain_tparams tparams in
      let sp = mk_span ($loc) in
      let vis = if ptype_with_api_ctors ~file:sp.file name.txt then Public else Private in
      let variants = List.map (fun v -> { v with var_vis = vis }) variants in
      DType (Private, name, tps, TDVariant variants, sp) }
  | PTYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; fields = separated_list(COMMA, field); RBRACE
    { let tps = plain_tparams tparams in
      DType (Private, name, tps, TDRecord fields, mk_span ($loc)) }
  | ALWAYSLINEAR; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    variants = separated_nonempty_list(PIPE, variant)
    { let tps = plain_tparams tparams in
      DAlwaysLinearType (Linear, Public, name, tps, TDVariant variants, mk_span ($loc)) }
  (* always_linear opaque type: every binding must be consumed, and the
     constructors are private to the module, as for `opaque type`.  The
     representation of a linear container (stdlib LinearMap) stays hidden. *)
  | ALWAYSLINEAR; OPAQUE; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    variants = separated_nonempty_list(PIPE, variant)
    { let tps = plain_tparams tparams in
      let private_variants = List.map (fun v -> { v with var_vis = Private }) variants in
      DAlwaysLinearType (Linear, Public, name, tps, TDVariant private_variants, mk_span ($loc)) }
  | ALWAYSLINEAR; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; fields = separated_list(COMMA, field); RBRACE
    { let tps = plain_tparams tparams in
      DAlwaysLinearType (Linear, Public, name, tps, TDRecord fields, mk_span ($loc)) }
  (* always_affine type: the affine twin of always_linear.  Every binding of
     the type is tracked as affine (droppable, not usable twice), with no
     per-site `affine` qualifier. *)
  | ALWAYSAFFINE; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    variants = separated_nonempty_list(PIPE, variant)
    { let tps = plain_tparams tparams in
      DAlwaysLinearType (Affine, Public, name, tps, TDVariant variants, mk_span ($loc)) }
  (* always_affine opaque type: as above, with private constructors. *)
  | ALWAYSAFFINE; OPAQUE; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    variants = separated_nonempty_list(PIPE, variant)
    { let tps = plain_tparams tparams in
      let private_variants = List.map (fun v -> { v with var_vis = Private }) variants in
      DAlwaysLinearType (Affine, Public, name, tps, TDVariant private_variants, mk_span ($loc)) }
  | ALWAYSAFFINE; TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; fields = separated_list(COMMA, field); RBRACE
    { let tps = plain_tparams tparams in
      DAlwaysLinearType (Affine, Public, name, tps, TDRecord fields, mk_span ($loc)) }
  (* Refinement alias: `type Pos = {Int | _ > 0}`, `type Vec(a, n : Int) =
     {List(a) | len(_) == n}`.  The right-hand side is a refinement type (a
     bare `type T = U` is a variant declaration); a binder form shares
     `{ name : ty` with a record and is told apart on `|`. *)
  | TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; t = ty_app; PIPE; p = refine_pred; RBRACE
    { alias_decl Public name tparams (TyRefine (t, None, p)) (mk_span $loc) }
  | TYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; b = lower_name; COLON; t = ty; PIPE; p = refine_pred; RBRACE
    { alias_decl Public name tparams (TyRefine (t, Some b, p)) (mk_span $loc) }
  | PTYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; t = ty_app; PIPE; p = refine_pred; RBRACE
    { alias_decl Private name tparams (TyRefine (t, None, p)) (mk_span $loc) }
  | PTYPE; name = upper_name; tparams = option(type_params); EQUALS;
    LBRACE; b = lower_name; COLON; t = ty; PIPE; p = refine_pred; RBRACE
    { alias_decl Private name tparams (TyRefine (t, Some b, p)) (mk_span $loc) }
  | TAG; name = upper_name
    (* Sugar: `tag Foo` ≡ `type Foo = Foo`  — a zero-arg phantom label type. *)
    { let sp = mk_span ($loc) in
      let ctor = { var_name = name; var_args = []; var_vis = Public } in
      DType (Public, name, [], TDVariant [ctor], sp) }
  | TYPE; _n = upper_name; error
    { error_raise
        "I was expecting `=` after the type name here:"
        (Some "type Name = Variant1 | Variant2(Int)")
        $startpos($3) }

derive_decl:
  | DERIVE; ifaces = separated_nonempty_list(COMMA, upper_name);
    FOR; type_name = upper_name
    { DDeriving (type_name, ifaces, mk_span ($loc)) }

satisfy_decl:
  | SATISFY; ifaces = separated_nonempty_list(COMMA, upper_name);
    FOR; types = separated_nonempty_list(COMMA, upper_name)
    { DSatisfy (ifaces, types, mk_span ($loc)) }

actor_decl:
  | ACTOR; _n = upper_name; error
    { error_raise
        "I was expecting `do` after the actor name here:"
        (Some "actor Name do\n    state { field: Type }\n    init ...\n    on Msg(x) do ... end\nend")
        $startpos($3) }
  | ACTOR; name = upper_name; DO;
    STATE; LBRACE; fields = separated_list(COMMA, field); RBRACE;
    init = actor_init;
    clauses = list(actor_clause);
    sup = option(supervise_block);
    items = list(actor_item);
    END
    { let (init_params, init_expr) = init in
      let mbs = List.filter_map (function `Mailbox (m, p) -> Some (m, p) | `Migrate _ -> None) clauses in
      let migs = List.filter_map (function `Migrate (m, p) -> Some (m, p) | `Mailbox _ -> None) clauses in
      let only what hint = function
        | [] -> None
        | [ (x, _) ] -> Some x
        | _ :: (_, pos2) :: _ ->
          error_raise
            (Printf.sprintf "An actor can declare only one `%s` clause; this is the second:" what)
            (Some hint) pos2
      in
      let mb = only "mailbox" "mailbox 1000 drop_old" mbs in
      let migrate = only "migrate" "migrate old -> { total: old.count }" migs in
      let handlers = List.filter_map (function `H h -> Some h | `S _ -> None) items in
      let stops = List.filter_map (function `S s -> Some s | `H _ -> None) items in
      let on_stop = match stops with
        | [] -> None
        | [(h, _)] -> Some h
        | _ :: (_, pos2) :: _ ->
          error_raise
            "An actor can declare only one `on_stop` block; this is the second:"
            (Some "on_stop do\n      flush(state)\n    end")
            pos2
      in
      DActor (Public, name,
              { actor_state = fields; actor_init_params = init_params;
                actor_init = init_expr; actor_handlers = handlers;
                actor_supervise = sup; actor_compat = "full"; actor_invariant = None;
                actor_mailbox = mb; actor_remote = false; actor_on_stop = on_stop;
                actor_internal = false; actor_migrate = migrate },
              mk_span ($loc)) }

(** What may follow `init`, before `supervise` and the handlers: a mailbox
    bound and a migrate clause, in either order, each at most once.  Both
    start with a contextual lower-case word, so they share one list: two
    separate `option(...)`s would be an LR(1) conflict on that word.
    `migrate` is contextual like `mailbox` (`fn migrate(...)` keeps working);
    the token after it tells the two apart (`mailbox N`, `migrate old ->`). *)
actor_clause:
  | m = mailbox_clause { `Mailbox (m, $startpos) }
  | kw = lower_name; old = soft_lower_name; ARROW; body = expr
    { if kw.txt <> "migrate" then
        error_raise
          (Printf.sprintf "I don't recognize `%s` here -- after `init`, an actor body continues with `mailbox N policy`, `migrate old -> { ... }`, a `supervise` block, or `on` handlers." kw.txt)
          (Some "migrate old -> { total: old.count }")
          $startpos(kw);
      `Migrate ((old, body), $startpos) }

(** `init { ... }`, or the parameterised form `init(env : T, n : Int) { ... }`
    (D24): the parameters are supplied at `spawn(A, env, n)` and are in scope
    in the init expression only.  `init()` is the zero-parameter spelling of
    the bare form.  Every parameter carries a type annotation: `spawn`'s
    arguments are checked against it, and the annotation is what a reader of
    the actor sees without hunting for spawn sites.  A parenthesised bare
    init expression (`init (mk())`) is therefore read as a parameter list and
    rejected with a hint; the state is a record, so nothing real wrote it.

    [INIT_PAREN] is `init` immediately followed by `(`: the token filter
    splits the two spellings (keyed on the NEXT token, like its soft-keyword
    demotions) because `init ()` followed by an expression start is otherwise
    an LR(1) shift/reduce conflict between the zero-parameter form and the
    unit literal as a bare init expression.  Outside an actor the token is an
    ordinary identifier (see [soft_lower_name]), so a function named `init`
    can still be called. *)
actor_init:
  | INIT_PAREN; LPAREN; RPAREN; e = expr
    { ([], e) }
  | INIT_PAREN; LPAREN; ps = separated_nonempty_list(COMMA, init_param); RPAREN; e = expr
    { (ps, e) }
  | INIT; e = expr
    { ([], e) }

init_param:
  | name = soft_lower_name; COLON; t = ty_needs
    { { param_name = name; param_ty = Some t; param_lin = Unrestricted } }
  | name = soft_lower_name; error
    { error_raise
        (Printf.sprintf "I need a type for the `init` parameter `%s`:" name.txt)
        (Some "init(env : Config) { count: env.start }")
        $startpos($2) }

(** An actor body item: an `on Msg(...)` handler, or the `on_stop do ... end`
    terminate callback (reusing the `app` block's keyword). `on_stop` may sit
    anywhere among the handlers; at most one is allowed. It is kept as a
    zero-param handler named `on_stop` (see Ast.actor_on_stop). *)
actor_item:
  | h = actor_handler { `H h }
  | ON_STOP; DO; body = block_body; END
    { `S ({ ah_msg = { txt = "on_stop"; span = mk_span ($loc($1)) };
            ah_params = []; ah_ensures = None; ah_body = body }, $startpos($1)) }

(** mailbox N policy — a bound on the actor's mailbox, declared with the
    actor rather than at every spawn site. Lowers to
    actor_set_mailbox_limit(pid, N, policy) right after each spawn. The
    policies are Actor.set_queue_limit's: drop_new 1, drop_old 2,
    block_sender 3 (compiled backend only).

    `mailbox` is CONTEXTUAL, not a reserved word: it is recognised only in
    this position (after `init`, before `supervise`/`on`, where no other
    lower-case identifier can start anything), so `fn mailbox(...)` and
    `let mailbox = ...` keep working — test/session/stream_actor.march
    names its transport constructor exactly that. *)
mailbox_clause:
  | kw = lower_name; n = INT; p = lower_name
    { if kw.txt <> "mailbox" then
        error_raise
          (Printf.sprintf "I don't recognize `%s` here -- after `init`, an actor body continues with `mailbox N policy`, `migrate old -> { ... }`, a `supervise` block, or `on` handlers." kw.txt)
          (Some "mailbox 1000 drop_old")
          $startpos(kw);
      let policy = match p.txt with
        | "drop_new" -> 1
        | "drop_old" -> 2
        | "block_sender" -> 3
        | other ->
          error_raise
            (Printf.sprintf "I don't know the mailbox policy `%s` -- it must be drop_new, drop_old or block_sender." other)
            (Some "mailbox 1000 drop_old")
            $startpos(p)
      in
      (n, policy) }

(** Application entry point:
      app MyApp do
        on_start do ... end   (* optional *)
        on_stop  do ... end   (* optional *)
        Supervisor.spec(:one_for_one, [...])
      end *)
app_decl:
  | APP; _n = upper_name; error
    { error_raise
        "I was expecting `do` after the app name here:"
        (Some "app MyApp do\n    Supervisor.spec(:one_for_one, [...])\nend")
        $startpos($3) }
  | APP; name = upper_name; DO;
    on_start = option(on_start_block);
    on_stop  = option(on_stop_block);
    body = block_body;
    END
    { DApp ({ app_name = name; app_body = body;
              app_on_start = on_start; app_on_stop = on_stop },
            mk_span ($loc)) }

on_start_block:
  | ON_START; DO; body = block_body; END
    { body }

on_stop_block:
  | ON_STOP; DO; body = block_body; END
    { body }

(** test "name" do ... end *)
test_decl:
  | TEST; name = STRING; DO; body = block_body; END
    { DTest ({ test_name = name; test_body = body }, mk_span ($loc)) }
  | TEST; _n = STRING; error
    { error_raise
        "I was expecting `do` to start the test body here:"
        (Some "test \"name\" do\n    assert expr\nend")
        $startpos($3) }
  | TEST; error
    { error_raise
        "I was expecting a string name for the test:"
        (Some "test \"my test name\" do\n    assert expr\nend")
        $startpos($2) }

(** describe "name" do test ... end — groups tests under a label *)
describe_decl:
  | DESCRIBE; name = STRING; DO; decls = describe_body; END
    { DDescribe (name, decls, mk_span ($loc)) }

describe_body:
  | { [] }
  | ds = describe_body; d = test_decl    { ds @ [d] }
  | ds = describe_body; d = describe_decl { ds @ [d] }

(** setup do ... end — runs before each test *)
setup_decl:
  | SETUP; DO; body = block_body; END
    { DSetup (body, mk_span ($loc)) }

(** setup_all do ... end — runs once before all tests *)
setup_all_decl:
  | SETUP_ALL; DO; body = block_body; END
    { DSetupAll (body, mk_span ($loc)) }

(** supervise do
      strategy one_for_one
      max_restarts 3 within 60
      WorkerA wa
      WorkerB wb
    end *)
supervise_block:
  | SUPERVISE; DO;
    STRATEGY; strat = restart_strategy_tok;
    MAX_RESTARTS; max_r = INT; WITHIN; win = INT;
    bo = option(backoff_clause);
    children = list(supervise_child);
    END
    { let names = List.map (fun (n, _, _, _) -> n) children in
      let tyfields = List.map (fun (n, t, args, (r, sd)) ->
        { sf_name = n; sf_ty = t; sf_init_args = args; sf_restart = r; sf_shutdown = sd }) children in
      { sc_fields = tyfields;
        sc_strategy = strat;
        sc_max_restarts = max_r;
        sc_window_secs = win;
        sc_order = names;
        sc_backoff = (match bo with Some b -> b | None -> default_backoff) } }

(* Optional, and block-level rather than per-child: the curve it tunes is
   computed from the supervisor's own state, not from any one child. *)
backoff_clause:
  | BACKOFF; kvs = nonempty_list(backoff_kv)
    { mk_backoff kvs $startpos }

backoff_kv:
  | k = lower_name; n = INT; pct = option(PERCENT)
    { (k.txt, n, pct <> None) }

supervise_child:
  | actor_type = upper_name; field_name = lower_name;
    mods = list(child_modifier)
    { (field_name, TyCon (actor_type, []), [],
       mk_child_spec field_name.txt mods $startpos) }
  (* `Child name(e1, e2)`: the child's `init` arguments (D24), evaluated once
     when the supervisor spawns and re-supplied on every respawn.  The
     supervisor's own `init` parameters are in scope here. *)
  | actor_type = upper_name; field_name = lower_name;
    LPAREN; args = separated_list(COMMA, expr); RPAREN;
    mods = list(child_modifier)
    { (field_name, TyCon (actor_type, []), args,
       mk_child_spec field_name.txt mods $startpos) }

(* Optional per-child restart policy. Placed as a labelled trailing modifier so
   a later `shutdown <ms>` field can be added in the same position without a
   grammar rework. Omitted means Permanent, which is what every supervise block
   written before this feature means. *)
child_modifier:
  | RESTART; t = restart_type_tok   { CmRestart t }
  | SHUTDOWN; sd = shutdown_spec_tok { CmShutdown sd }

shutdown_spec_tok:
  | n = INT           { ShutdownMs n }
  | w = lower_name    { mk_shutdown_word w.txt w.span }

restart_type_tok:
  | PERMANENT  { Permanent }
  | TRANSIENT  { Transient }
  | TEMPORARY  { Temporary }

restart_strategy_tok:
  | ONE_FOR_ONE  { OneForOne }
  | ONE_FOR_ALL  { OneForAll }
  | REST_FOR_ONE { RestForOne }
  | w = lower_name { mk_strategy_word w.txt w.span }

actor_handler:
  | ON; msg = upper_name; LPAREN; params = separated_list(COMMA, param); RPAREN;
    ens = option(preceded(ENSURES, expr));
    DO; body = block_body; END
    { { ah_msg = msg; ah_params = params; ah_ensures = ens; ah_body = body } }

(** Protocol (binary session type) declaration:
    protocol Transfer do
      Client -> Server : Request(String)
      Server -> Client : Response(Int)
      loop do
        Client -> Server : More(String)
        Server -> Client : Ack()
      end
    end

    A `loop` body (or a `choose` branch nested inside one) may end in `stop`
    to exit the loop instead of repeating it — `stop` is a CONTEXTUAL
    keyword (plain `lower_name`, not reserved elsewhere):
    protocol Stream do
      loop do
        Prod -> Cons : Int
        choose by Cons:
          more -> Cons -> Prod : Bool
          done -> Cons -> Prod : Bool
                  stop
        end
      end
    end *)
protocol_decl:
  | PROTOCOL; name = upper_name; DO; steps = list(protocol_step); END
    { DProtocol (name, { proto_steps = steps; proto_attrs = [] }, mk_span ($loc)) }

protocol_step:
  | sender = upper_name; ARROW; receiver = upper_name; COLON; t = ty
    { ProtoMsg (sender, receiver, t, None) }
  (* A message step with a crash branch: `A -> B : T or crash do ... end`.
     `or` (ORWORD) is a soft keyword that Token_filter keeps only when `crash`
     follows it, so after `ty` the lookahead is either ORWORD (shift) or a
     token that ends the step (reduce): no conflict with a `stop` step
     following a plain message. *)
  | sender = upper_name; ARROW; receiver = upper_name; COLON; t = ty;
    ORWORD; c = lower_name; DO; crash = list(protocol_step); END
    { if c.txt <> "crash" then
        error_raise
          (Printf.sprintf "I don't recognize `or %s` here — a message step can only be followed by `or crash do ... end`." c.txt)
          None $startpos(c)
      else ProtoCrashOr (ProtoMsg (sender, receiver, t, None), crash, mk_span $loc) }
  (* The labelled form of the same: `item: A -> B : T or crash do ... end`. *)
  | label = lower_name; COLON; sender = upper_name; ARROW; receiver = upper_name; COLON; t = ty;
    ORWORD; c = lower_name; DO; crash = list(protocol_step); END
    { if c.txt <> "crash" then
        error_raise
          (Printf.sprintf "I don't recognize `or %s` here — a message step can only be followed by `or crash do ... end`." c.txt)
          None $startpos(c)
      else ProtoCrashOr (ProtoMsg (sender, receiver, t, Some label), crash, mk_span $loc) }
  (* `role R needs IO.FileWrite, IO.NetConnect`: the role's capability grant
     (ROLE is soft: Token_filter keeps it only before an uppercase name).
     Each path is dot-joined into one name carrying the path's span, so the
     typechecker can point a did-you-mean at the exact path.  Ordering (before
     every message step) and the role's existence are the typechecker's
     checks, not the grammar's, so the message can name the protocol. *)
  | ROLE; r = upper_name; NEEDS; caps = separated_nonempty_list(COMMA, cap_path)
    { let join (p : name list) : name =
        match p with
        | [] -> assert false
        | first :: _ ->
          let last = List.nth p (List.length p - 1) in
          { txt = String.concat "." (List.map (fun (n : name) -> n.txt) p);
            span = { first.span with end_line = last.span.end_line; end_col = last.span.end_col } }
      in
      ProtoRoleNeeds (r, List.map join caps, mk_span $loc) }
  (* `may crash A, B`: the roles that may crash (MAY likewise soft). *)
  | MAY; c = lower_name; roles = separated_nonempty_list(COMMA, upper_name)
    { if c.txt <> "crash" then
        error_raise
          (Printf.sprintf "I don't recognize `may %s` here — the only declaration step is `may crash Role, ...`." c.txt)
          None $startpos(c)
      else ProtoMayCrash (roles, mk_span $loc) }
  (* A labelled message step, `item: Prod -> Cons : Int`: the label names the
     message (`@[endpoints]` generates `send_Item`/`recv_Item`/`Got_Item`
     instead of `send_Msg_Prod_Cons_1`).  Lowercase like a branch label; the
     constructor is its capitalisation.  Distinct from the bare `lower_name`
     alternative below (`stop`) by the COLON that follows it. *)
  | label = lower_name; COLON; sender = upper_name; ARROW; receiver = upper_name; COLON; t = ty
    { ProtoMsg (sender, receiver, t, Some label) }
  | LOOP; DO; steps = list(protocol_step); END
    { ProtoLoop (steps, false) }
  (* `loop atomic do ... end` (D27): a loop whose iterations must not be cut
     between them, so its head is not a drain point.  `atomic` is a
     contextual identifier here, like `stop` below: not a keyword. *)
  | LOOP; kw = lower_name; DO; steps = list(protocol_step); END
    { if kw.txt = "atomic" then ProtoLoop (steps, true)
      else
        error_raise
          (Printf.sprintf
             "I don't recognize `loop %s` here — the only loop modifier is `atomic` \
              (`loop atomic do ... end`, a loop whose head is not a drain point)."
             kw.txt)
          None $startpos(kw) }
  | CHOOSE; BY; chooser = upper_name; COLON; option(arm_sep); branches = separated_nonempty_list(arm_sep, choose_branch); END
    { ProtoChoice (chooser, branches) }
  | id = lower_name
    { if id.txt = "stop" then ProtoStop (mk_span $loc)
      else
        error_raise
          (Printf.sprintf
             "I don't recognize `%s` here — the only protocol step allowed \
              is `stop` (to exit an enclosing `loop`)."
             id.txt)
          None $startpos(id) }

choose_branch:
  | option(PIPE); label = lower_name; ARROW; steps = list(protocol_step)
    { (label, steps) }

(** Nested module: mod Name do ... end  or  mod A.B.C do ... end *)
mod_decl:
  | MOD; path = upper_dot_path; DO; decls = decl_list_r; END
    { let name = join_mod_path path in
      DMod (name, Public, group_fn_clauses decls, mk_span ($loc)) }
  | MOD; _n = upper_dot_path; error
    { error_raise
        "I was expecting `do` after the module name here:"
        (Some "mod Name do\n    ...\nend")
        $startpos($3) }

(** Import declaration: use A.B.* or use A.B.{f,g} or use A.B.foo or use A
    Multi-level module paths are handled via the right-recursive use_path_tail
    nonterminal, which avoids LALR(1) shift/reduce conflicts: after each DOT,
    the lookahead (UPPER_IDENT vs LOWER_IDENT vs STAR vs LBRACE) unambiguously
    selects which branch to take. *)
use_decl:
  | USE; head = upper_name; tail = use_path_tail
    { let (path_rest, sel) = tail in
      DUse ({ use_path = head :: path_rest; use_sel = sel }, mk_span ($loc)) }

(* Right-recursive tail for use paths.  After the leading UPPER_IDENT the
   lookahead determines which alternative applies:
     DOT STAR        -> UseAll       -- use A.STAR
     DOT LBRACE      -> UseNames     -- use A.{f,g}
     DOT UPPER_IDENT -> recurse      -- use A.B....
     DOT LOWER_IDENT -> UseNames[1]  -- use A.foo
     empty           -> UseSingle    -- use A *)
use_path_tail:
  |   { ([], UseSingle) }
  | DOT; sel = use_selector
    { ([], sel) }
  | DOT; seg = upper_name; tail = use_path_tail
    { let (rest, sel) = tail in (seg :: rest, sel) }
  | DOT; name = lower_name
    { ([], UseNames [name]) }

use_selector:
  | STAR
    { UseAll }
  | LBRACE; names = separated_list(COMMA, lower_name); RBRACE
    { UseNames names }

(** Elixir-style import: import Mod, import Mod.Sub, import Mod.Sub.{A, B},
    import Mod.Sub, only: [f,g], import Mod.Sub, except: [f,g]
    Multi-level module paths are handled via the right-recursive import_path_tail
    nonterminal, analogous to use_path_tail: after each DOT, the lookahead
    (UPPER_IDENT vs LBRACE) unambiguously selects which branch to take. *)
import_decl:
  | IMPORT; head = upper_name; tail = import_path_tail
    { let (path_rest, sel) = tail in
      DUse ({ use_path = head :: path_rest; use_sel = sel }, mk_span ($loc)) }

(* Right-recursive tail for import paths.  After the leading UPPER_IDENT the
   lookahead determines which alternative applies:
     empty           -> UseAll          -- import A
     COMMA ONLY      -> UseNames        -- import A, only: [f,g]
     COMMA EXCEPT    -> UseExcept       -- import A, except: [f,g]
     DOT LBRACE      -> UseNames        -- import A.{B, C}
     DOT UPPER_IDENT -> recurse         -- import A.B.... *)
import_path_tail:
  |   { ([], UseAll) }
  | COMMA; ONLY; COLON; LBRACKET; names = separated_list(COMMA, lower_name); RBRACKET
    { ([], UseNames names) }
  | COMMA; EXCEPT; COLON; LBRACKET; names = separated_list(COMMA, lower_name); RBRACKET
    { ([], UseExcept names) }
  | DOT; LBRACE; names = separated_list(COMMA, any_name); RBRACE
    { ([], UseNames names) }
  | DOT; seg = upper_name; tail = import_path_tail
    { let (rest, sel) = tail in (seg :: rest, sel) }

(** alias Long.Name, as: Short  or  alias Long.Name as Short  or  alias Long.Name *)
alias_decl_rule:
  | ALIAS; path = upper_dot_path; COMMA; AS; COLON; short = upper_name
    { DAlias ({ alias_path = path; alias_name = short }, mk_span ($loc)) }
  | ALIAS; path = upper_dot_path; AS; short = upper_name
    { DAlias ({ alias_path = path; alias_name = short }, mk_span ($loc)) }
  | ALIAS; path = upper_dot_path
    { let last = List.nth path (List.length path - 1) in
      DAlias ({ alias_path = path; alias_name = last }, mk_span ($loc)) }

(** Name accepting both uppercase (type/constructor) and lowercase (function) identifiers *)
any_name:
  | n = lower_name { n }
  | n = upper_name { n }

upper_dot_path:
  | name = upper_name { [name] }
  | name = upper_name; DOT; rest = upper_dot_path { name :: rest }

(** Capability manifest: needs IO.Network, IO.Clock
    Each path is a dot-separated sequence of uppercase names stored as a name
    list, optionally followed by a PATH SCOPE:  needs IO.FileRead("/etc/app").
    A scope narrows the capability to that directory subtree; its absence means
    any path.  Only filesystem capabilities accept one — the typechecker
    rejects a scope elsewhere rather than ignoring it. *)
(** A per-function capability bound in a function header:
      fn fetch(url) : String needs IO.NetConnect do ... end
      fn len(s) needs () do ... end
      fn load(p) needs IO.FileRead("/srv/") do ... end
    Each entry may carry a scope, written and encoded as in a module
    [needs] ([scoped_cap_path]); a scope is enforced at run time
    (ocap phase 4). *)
fn_needs_clause:
  | NEEDS; es = separated_nonempty_list(COMMA, clause_elem)
    { (* ocap phase 8c: a capture variable in the clause says the function may
         run what that value carries (design §4.3).  It has no run-time
         meaning, so it rides in an attribute, and a clause of variables
         alone sets no limit (`needs c` is not `needs ()`); `needs (), c`
         limits the function's own reach to nothing. *)
      let caps = List.concat_map (function `Caps cs -> cs | `Var _ -> []) es in
      let vars = List.filter_map (function `Var (n : name) -> Some n.txt | `Caps _ -> None) es in
      let has_caps = List.exists (function `Caps _ -> true | `Var _ -> false) es in
      ((if has_caps then Some (caps, mk_span ($loc)) else None), vars) }

clause_elem:
  | LPAREN; RPAREN { `Caps [] }
  | p = scoped_cap_path { `Caps [ p ] }
  | n = lower_name { `Var n }

(** An interface method's bound, [fn m : t needs A.B, C]: plain capability
    paths only.  It bounds other modules' impls statically and is never a
    run-time frame, so it has no scope. *)
method_needs_clause:
  | NEEDS; LPAREN; RPAREN { ([], mk_span ($loc)) }
  | NEEDS; caps = separated_nonempty_list(COMMA, cap_path) { (caps, mk_span ($loc)) }

needs_decl:
  | NEEDS; caps = separated_nonempty_list(COMMA, scoped_cap_path)
    { DNeeds (caps, mk_span ($loc)) }

(* A scope may carry options after a comma, and options alone stand for "any
   host": needs IO.NetConnect("example.com", methods(get), no_redirects),
   needs IO.NetConnect(no_redirects).  The options ride in the scope string as
   "<scope>;<option>;..." so the AST type of [DNeeds] does not change; the
   typechecker validates them (lib/caps/host_scope.ml). *)
scoped_cap_path:
  | p = cap_path { (p, None) }
  | p = cap_path; LPAREN; s = STRING; rest = scope_rest; RPAREN
    { scope_string_ok s $startpos(s);
      (* "" then more would encode exactly as the options-only form below
         (`IO.Mut("", "b")` and `IO.Mut(name("b"))` both ";name=b"), so the
         empty first string is refused here, where the two still differ. *)
      if s = "" && rest <> [] then
        error_raise ~code:March_errors.Code.invalid_cap_scope
          "A scope's first string cannot be empty."
          (Some "Drop the empty string: `needs IO.Registry(prefix(\"w.\"))` \
                 scopes to a prefix alone.")
          $startpos(s);
      (p, Some (String.concat ";" (s :: rest))) }
  | p = cap_path; LPAREN; os = separated_nonempty_list(COMMA, scope_option); RPAREN
    { (p, Some (";" ^ String.concat ";" os)) }

(* After the first string: further strings (each becomes the option
   "name=<s>"), then options.  Strings may not follow an option.  Several
   names and string-argument options still ride in the one scope string, so
   the AST type of [DNeeds] does not change; a string containing `;`, `=` or
   `,` could be confused with the encoding and is refused by the scope
   validation, not here. *)
scope_rest:
  |                                                  { [] }
  | COMMA; s = STRING; r = scope_rest
    { scope_string_ok s $startpos(s); ("name=" ^ s) :: r }
  | COMMA; o = scope_option; r = scope_option_tail   { o :: r }

scope_option_tail:
  |                                                  { [] }
  | COMMA; o = scope_option; r = scope_option_tail   { o :: r }

(* `no_redirects`, `methods(get, head)` stored as "methods=get,head", or a
   string argument, `prefix("w.")` stored as "prefix=w.".

   One surface form per encoding (ocap p2b ruling R16): `methods` is the one
   option that takes identifiers, every other valued option takes one
   string, and `name(...)` is no option at all (a further name is a further
   string, `IO.Mut("a", "b")`).  Otherwise `prefix(w)` and `prefix("w")`, or
   `IO.Mut("a", "b")` and `IO.Mut("a", name(b))`, would encode alike, and
   the formatter could print back only one of each pair. *)
scope_option:
  | o = LOWER_IDENT { o }
  | o = LOWER_IDENT; LPAREN; vs = separated_nonempty_list(COMMA, LOWER_IDENT); RPAREN
    { if o <> "methods" then
        error_raise ~code:March_errors.Code.invalid_cap_scope
          ?fix:(match vs with
                | [ v ] when o = "prefix" ->
                  (* `prefix(w)` -> `prefix("w")`: the one legal spelling.
                     Only `prefix` takes a string: quoting the argument of
                     another option (`no_redirects(w)`) would not make the
                     scope valid, so no fix is offered there. *)
                  Some (replace_fix $loc(vs) ("\"" ^ v ^ "\""))
                | _ -> None)
          (if o = "prefix" || o = "name" then
             Printf.sprintf "`%s(...)` takes a quoted string, not a name." o
           else
             Printf.sprintf "`%s(...)` is not a scope option that takes a value." o)
          (Some (if o = "name" then
                   "A further name is a further string: `needs IO.Mut(\"a\", \"b\")`."
                 else if o = "prefix" then
                   Printf.sprintf "Quote it: `prefix(\"%s\")`." (String.concat ", " vs)
                 else
                   "Only `prefix(\"...\")` takes a string and `methods(...)` takes \
                    method names; `no_redirects` is written bare."))
          $startpos(o);
      o ^ "=" ^ String.concat "," vs }
  | o = LOWER_IDENT; LPAREN; s = STRING; RPAREN
    { if o = "methods" then
        error_raise ~code:March_errors.Code.invalid_cap_scope
          "`methods(...)` takes HTTP method names, not a string."
          (Some (Printf.sprintf "Write the names bare: `methods(%s)`." s))
          $startpos(o);
      if o = "name" then
        error_raise ~code:March_errors.Code.invalid_cap_scope
          "`name(...)` is not a scope option."
          (Some "A further name is a further string: `needs IO.Mut(\"a\", \"b\")`.")
          $startpos(o);
      scope_string_ok s $startpos(s);
      o ^ "=" ^ s }

cap_path:
  | id = upper_name { [id] }
  | id = upper_name; DOT; rest = cap_path { id :: rest }

proof_cap_decl:
  | PROOFCAP; name = upper_name; dict = proof_cap_dict
    { DProofCap (name, dict, mk_span ($loc)) }

(** Optional runtime-dictionary type on a proof-cap declaration:
    `proof cap Live with SessionOps`.  Absent means the capability stays
    runtime-erased, which is every capability written before this existed.

    KNOWN CONFLICT (verified 2026-08-31: this rule took the grammar from 10
    shift/reduce conflicts to 11; the total is 7 since 2026-10-08, when the
    `let?`/`let*` annotation errors stopped parsing a type and 4 others went).  After `PROOFCAP upper_name` with `WITH`
    ahead, menhir cannot decide between reducing the empty `proof_cap_dict`
    and shifting, because the REPL entry point's `repl_sequence` can itself
    BEGIN with `WITH`.  Menhir resolves it by shifting, which is the reading
    this rule wants; the only casualty is a REPL session that types
    `proof cap X` and then opens a fresh `with ...` sequence on the next token,
    where the `with` binds to the capability.  Restructuring into two explicit
    productions does not remove it — the ambiguity is in `repl_sequence`'s
    first set, not in this rule's shape. *)
proof_cap_dict:
  |                          { None }
  | WITH; t = upper_name     { Some t }

cap_no_panic_decl:
  | CAP_NO_PANIC
    { DOpts (["no_panic"], mk_span ($loc)) }

cap_pure_decl:
  | CAP_PURE
    { DOpts (["pure"], mk_span ($loc)) }

cap_no_extern_decl:
  | CAP_NO_EXTERN
    { DOpts (["no_extern"], mk_span ($loc)) }

cap_deterministic_decl:
  | CAP_DETERMINISTIC
    { DOpts (["deterministic"], mk_span ($loc)) }

cap_no_alloc_decl:
  | CAP_NO_ALLOC
    { DOpts (["no_alloc"], mk_span ($loc)) }

cap_verified_decl:
  | CAP_VERIFIED
    { DOpts (["verified"], mk_span ($loc)) }

(** `cap total` (termination design §4.1, D2, phase 4): every function of the
    decl list must be shown to terminate; `main` is exempt. *)
cap_total_decl:
  | CAP_TOTAL
    { DOpts (["total"], mk_span ($loc)) }

(** Compiler-enforced state-machine transitions:
    transitions Handle do
      ConnTag: Closed -> Open   via open_conn
      ConnTag: Open -> Closed   via close
    end *)
transitions_decl:
  | TRANSITIONS; handle_ty = upper_name; DO; arms = list(transition_arm); END
    { DTransitions (handle_ty, arms, mk_span ($loc)) }

transition_arm:
  | resource = upper_name; COLON; from_st = upper_name; ARROW; to_st = upper_name; VIA; fn_name = lower_name
    { { tr_resource = resource; tr_from = from_st; tr_to = to_st;
        tr_via = fn_name; tr_span = mk_span ($loc) } }

(** Interface (typeclass) definition: interface Eq(a) do fn eq: a -> a -> Bool end
    Optional requires clause: interface Ord(a) requires Eq(a) do ... end *)
interface_decl:
  | INTERFACE; name = upper_name; LPAREN; param = lower_name; RPAREN;
    superclasses = loption(preceded(REQUIRES, separated_nonempty_list(COMMA, constraint_expr)));
    DO; items = list(iface_item); END
    { DInterface ({
        iface_name = name;
        iface_param = param;
        iface_superclasses = superclasses;
        iface_assoc_types = [];
        iface_methods = List.filter_map (function `M m -> Some m | `L _ -> None) items;
        iface_laws = List.filter_map (function `L l -> Some l | `M _ -> None) items;
      }, mk_span ($loc)) }
  | INTERFACE; _n = upper_name; error
    { error_raise
        "Interfaces need a type parameter in parentheses:"
        (Some "interface Name(a) do\n    fn method: a -> a\nend")
        $startpos($3) }

iface_item:
  | m = method_sig { `M m }
  | l = iface_law { `L l }

(** A law: `@[lemma] fn name(params) : {Unit | P}`, a lemma with no body,
    that every impl of the interface must satisfy. *)
iface_law:
  | attrs_args = nonempty_list(fn_attr); FN; name = lower_name;
    _lp = LPAREN; params = separated_list(COMMA, fn_param); _rp = RPAREN; ret = ret_annot
    { let attrs = List.map fst attrs_args in
      if not (List.mem "lemma" attrs) then
        error_raise
          "An interface can declare laws, written as `@[lemma]` signatures with no body:"
          (Some "interface Monoid(a) do\n    @[lemma]\n    fn combine_assoc(x : a, y : a, z : a) : {Unit | combine(combine(x, y), z) == combine(x, combine(y, z))}\nend")
          $startpos(attrs_args);
      { fn_name = name; fn_vis = Public; fn_doc = None; fn_attrs = attrs;
        fn_ret_ty = Some ret;
        fn_clauses = [{ fc_params = params; fc_guard = None;
                        fc_body = ETuple ([], mk_span ($loc));
                        fc_span = mk_span ($loc);
                        fc_params_span = mk_span ($startpos(_lp), $endpos(_rp)) }];
        fn_bounds = []; fn_attr_args = attr_args_of attrs_args; fn_needs = None } }

method_sig:
  | FN; name = lower_name; COLON; t = ty; needs = option(method_needs_clause);
    default = option(preceded_by_do_end(expr))
    { { md_name = name; md_ty = t; md_default = default; md_needs = needs } }

%inline preceded_by_do_end(X):
  | DO; x = X; END { x }

(** Interface implementation: impl Eq(Int) do fn eq(x, y) do x == y end end
    Also accepts dotted names: impl Conduit.Storage(T) do ... end
    (equivalent to: import Conduit; impl Storage(T) do ... end) *)
impl_decl:
  | IMPL; iface_path = upper_dot_path; LPAREN; t = ty; RPAREN;
    constraints = loption(preceded(WHEN, separated_nonempty_list(COMMA, constraint_expr)));
    DO; methods = list(impl_item); END
    { let iface = let joined = String.concat "." (List.map (fun n -> n.txt) iface_path) in
                  mk_name joined $loc(iface_path) in
      DImpl ({
        impl_iface = iface;
        impl_ty = t;
        impl_constraints = constraints;
        impl_assoc_types = [];
        impl_methods =
          List.filter_map (function
            | DFn (def, _) -> Some (def.fn_name, def)
            | _ -> None) methods;
      }, mk_span ($loc)) }
  | IMPL; _iface = upper_dot_path; error
    { error_raise
        "Implementations need a type argument in parentheses:"
        (Some "impl InterfaceName(ConcreteType) do\n    fn method(x) do ... end\nend")
        $startpos($3) }

(** An impl method, or an attributed one: `@[lemma] fn law(..) do .. end` is
    the impl's proof of the interface's law of that name. *)
impl_item:
  | d = fn_decl { d }
  | attrs_args = nonempty_list(fn_attr); d = fn_decl
    { match d with
      | DFn (def, span) ->
        DFn ({ def with fn_attrs = List.map fst attrs_args @ def.fn_attrs; fn_attr_args = attr_args_of attrs_args }, span)
      | d -> d }

bounded_pred:
  | kind = quantifier_kind; binder = lower_name; IN; domain = bounded_domain; COMMA; body = expr
    { let open March_ast.Bounded_pred in
      (match domain with
       | Elements (EApp (EVar {txt = ("elts" | "keys"); _}, [_], _)) | Range _ -> ()
       | Elements _ -> error_raise "A bounded set domain must be `elts(xs)` or `keys(map)`." None $startpos(domain));
      make {kind; binder; domain; body; span = mk_span $loc} }
  | _kind = quantifier_kind; _binder = lower_name; error
    { error_raise "Quantifiers require a bound: use `in lo..hi`, `in elts(xs)`, or `in keys(map)`." None $startpos($3) }

quantifier_kind:
  | FORALL { March_ast.Bounded_pred.Forall }
  | EXISTS { March_ast.Bounded_pred.Exists }

bounded_domain:
  | lo = expr_add; DOTDOT; hi = expr_add { March_ast.Bounded_pred.Range (lo, hi) }
  | s = expr_add { March_ast.Bounded_pred.Elements s }

constraint_expr:
  | path = upper_dot_path; LPAREN; t = ty; RPAREN
    { let name = let joined = String.concat "." (List.map (fun n -> n.txt) path) in
                 mk_name joined $loc(path) in
      (name, [t]) }

(** Module signature: sig Collections do fn insert: Int -> List -> Int end *)
sig_decl:
  | SIG; name = upper_name; DO; items = list(sig_item); END
    { let types = List.filter_map fst items in
      let fns   = List.filter_map snd items in
      DSig (name, { sig_types = types; sig_fns = fns }, mk_span ($loc)) }

(* Each sig_item returns (type_entry option, fn_entry option) *)
sig_item:
  | TYPE; name = upper_name; params = list(lower_name)
    { (Some (name, params), None) }
  | FN; name = lower_name; COLON; t = ty
    { (None, Some (name, t)) }

(** FFI resource: `resource Hasher` — an opaque, RC-managed native handle type.
    Desugars to an abstract type (no constructors) so it stays heap-boxed (never
    newtype/niche-unboxed) and Perceus drops it, running the destructor wired in
    by march_resource_new. Only constructible/inspectable via extern functions. *)
resource_decl:
  | RESOURCE; name = upper_name
    { DType (Public, name, [], TDVariant [], mk_span ($loc)) }

(** FFI extern block: extern "libc": Cap(LibC) do fn malloc(n: Int): Int end *)
extern_decl:
  | EXTERN; lib = STRING; COLON; cap = ty; DO;
    fns = list(extern_fn_decl); END
    { DExtern ({
        ext_lib_name = lib;
        ext_cap_ty = cap;
        ext_fns = fns;
      }, mk_span ($loc)) }

extern_fn_decl:
  | mods = list(extern_modifier); FN; name = lower_name;
    LPAREN; params = separated_list(COMMA, ffi_param); RPAREN;
    COLON; ret = ty; sym = option(preceded(EQUALS, STRING))
    { { ef_name = name;
        ef_params = List.map (fun ((n, t), _) -> (n, t)) params;
        ef_param_consumed = List.map snd params;
        ef_blocking = List.mem "blocking" mods;
        ef_raises = List.mem "raises" mods;
        ef_ret_ty = ret; ef_symbol = sym } }

(* Contextual modifier words before an extern `fn` (not reserved keywords):
   `blocking` (dispatch on an OS thread) and `raises` (env-routed errors —
   the binding takes a march_env* and returns the bare Ok payload). *)
extern_modifier:
  | kw = lower_name
    { match kw.txt with
      | "blocking" | "raises" -> kw.txt
      | other ->
        error_raise
          (Printf.sprintf "unexpected `%s` before `fn` in extern block; \
                           the only modifiers are `blocking` and `raises`" other)
          None $startpos }

(* An extern parameter, optionally prefixed with the contextual word `consume`
   (ownership transferred to the binding; the binding must drop or store it —
   March will not).  `consume` is NOT a reserved keyword (it is a common
   identifier in linear-types code) — it is recognized only here, as the leading
   word of an extern parameter, via the two-identifier form. *)
ffi_param:
  | kw = lower_name; name = lower_name; COLON; t = ty
    { if kw.txt <> "consume" then
        error_raise
          (Printf.sprintf "unexpected `%s` before extern parameter `%s`; \
                           the only parameter modifier is `consume`" kw.txt name.txt)
          None $startpos;
      ((name, t), true) }
  | name = lower_name; COLON; t = ty
    { ((name, t), false) }

(* ---- Types ---- *)

type_annot:
  | COLON; t = ty { t }

ret_annot:
  | COLON; t = ty { t }

type_params:
  | LPAREN; ps = separated_nonempty_list(COMMA, type_param); RPAREN { ps }

type_param:
  | n = lower_name { (n, None) }
  | n = lower_name; COLON; t = ty { (n, Some t) }

ty_eof:
  | t = ty EOF { t }

ty:
  | t = ty_nat_add ARROW u = ty { abstract_definer_arrow t u $startpos(u) }
  | t = ty_nat_add { t }

(* A type that may carry a written capture set (ocap phase 8c): a
   parameter's or a field's type, and inside parentheses.  Not a return type
   or a let annotation directly: there a bare trailing `needs` is the
   function's clause, so a result's own set is written `: (T needs S)`.  One
   element bare, several in parentheses, so a set never runs into the commas
   of the list it sits in: `f : a -> b needs (c, IO.Console), x : Int`. *)
ty_needs:
  | t = ty { t }
  | t = ty; n = needs_set { attach_needs t n }

needs_set:
  | NEEDS; LPAREN; RPAREN { [] }
  | NEEDS; e = needs_elem { [ e ] }
  | NEEDS; LPAREN; es = separated_nonempty_list(COMMA, needs_elem); RPAREN { es }

needs_elem:
  | n = lower_name { NeedsVar n }
  | p = scoped_cap_path { NeedsScope (fst p, snd p) }

ty_nat_add:
  | a = ty_nat_add PLUS b = ty_nat_mul { TyNatOp (NatAdd, a, b) }
  | t = ty_nat_mul { t }

ty_nat_mul:
  | a = ty_nat_mul STAR b = ty_app { TyNatOp (NatMul, a, b) }
  | t = ty_app { t }

(* A type argument may carry a set, as a parameter's type may: inside the
   parentheses nothing else can follow `needs`, so `List(Int -> Int needs c)`
   reads as `List((Int -> Int needs c))`. *)
ty_app:
  | id = upper_name; LPAREN; args = separated_nonempty_list(COMMA, ty_needs); RPAREN
    { TyCon (id, args) }
  | id = upper_name; DOT; rest = dotted_upper_tail; LPAREN; args = separated_nonempty_list(COMMA, ty_needs); RPAREN
    { let joined = id.txt ^ "." ^ String.concat "." (List.map (fun (n : March_ast.Ast.name) -> n.txt) rest) in
      TyCon (mk_name joined $loc, args) }
  | t = ty_post { t }

(* `T[p]`: an abstract refinement applied to a type, `{T | p(_)}`.  The binder
   is the marker `Some "_"`: a user cannot write `{_ : T | …}` (`_` is not a
   [lower_name]), so the shorthand stays recognisable — [show_ty] prints it
   back, and an arrow whose codomain is `Bool[p]` reads it as a definer
   ([abstract_definer_arrow]).  It means exactly `{T | p(_)}`.  Adds no
   shift/reduce conflict (7 before and after, 2026-10-08). *)
ty_post:
  | t = ty_atom { t }
  | t = ty_atom; LBRACKET; p = lower_name; RBRACKET
    { let u = mk_name "_" $loc in
      TyRefine (t, Some u, EApp (EVar p, [ EVar u ], mk_span $loc)) }

ty_atom:
  | n = INT { TyNat n }
  | id = LOWER_IDENT { TyVar (mk_name id $loc) }
  | id = upper_name; DOT; rest = dotted_upper_tail
    { (* Dotted type name: IO.Network → TyCon("IO.Network", []) *)
      let joined = id.txt ^ "." ^ String.concat "." (List.map (fun (n : March_ast.Ast.name) -> n.txt) rest) in
      TyCon (mk_name joined $loc, []) }
  | id = upper_name { TyCon (id, []) }
  (* `affine scoped H` is `scoped affine H`: `scoped` outermost, the one form
     desugar takes off a callback's parameter type (desugar_fn_def_tys). *)
  | LINEAR; t = ty_atom { scoped_outside Linear t }
  | AFFINE; t = ty_atom { scoped_outside Affine t }
  | SCOPED; t = ty_atom { TyScoped t }
  | LPAREN; RPAREN { TyTuple [] }
  | LPAREN; t = ty; RPAREN { t }
  | LPAREN; t = ty; n = needs_set; RPAREN { attach_needs t n }
  | LPAREN; t = ty; COMMA; ts = separated_nonempty_list(COMMA, ty); RPAREN
    { TyTuple (t :: ts) }
  (* Refinement type, no binder: { Int | _ >= 0 }, { List(a) | len(_) > 0 }.
     Base is a [ty_app] (constructor/atom application) — function-arrow and
     nat-arithmetic bases are not refined directly in v1. *)
  | LBRACE; t = ty_app; PIPE; p = refine_pred; RBRACE
    { TyRefine (t, None, p) }
  (* Refinement type with binder: { v : Int | v != 0 }.  Shares the
     `lower_name COLON ty` prefix with a record field; menhir resolves on the
     PIPE (refinement) vs COMMA/RBRACE (record) lookahead. *)
  | LBRACE; name = lower_name; COLON; t = ty; PIPE; p = refine_pred; RBRACE
    { TyRefine (t, Some name, p) }
  | LBRACE; fields = separated_nonempty_list(COMMA, ty_record_field); RBRACE
    { TyRecord fields }

(* A refinement predicate whose `&&` conjuncts may each carry an
   author-written message, shown when that conjunct is the one a call fails:
   `{Int | _ >= 0 else "index must not be negative" && _ < len(xs) else "…"}`.
   `else` binds tighter than `&&` ([Refine_msg.attach]), and a predicate with
   no message is an ordinary [expr]. *)
refine_pred:
  | p = expr { p }
  | p = expr; ELSE; msg = STRING
    { March_ast.Refine_msg.attach p msg (mk_span $loc) }
  | p = expr; ELSE; msg = STRING; AND; rest = refine_pred
    { EApp (EVar (mk_name "&&" $loc), [ March_ast.Refine_msg.attach p msg (mk_span $loc(msg)); rest ],
            mk_span $loc) }

ty_record_field:
  | name = lower_name; COLON; t = ty_needs { (name, t) }

dotted_upper_tail:
  | id = upper_name { [id] }
  | id = upper_name; DOT; rest = dotted_upper_tail { id :: rest }

variant:
  | name = upper_name; LPAREN; args = separated_nonempty_list(COMMA, ty_needs); RPAREN
    { { var_name = name; var_args = args; var_vis = Public } }
  | name = upper_name
    { { var_name = name; var_args = []; var_vis = Public } }
  | a = ATOM; LPAREN; args = separated_nonempty_list(COMMA, ty); RPAREN
    { { var_name = mk_name a $loc; var_args = args; var_vis = Public } }
  | a = ATOM
    { { var_name = mk_name a $loc; var_args = []; var_vis = Public } }

field:
  | name = lower_name; COLON; t = ty_needs
    { { fld_name = name; fld_ty = t; fld_lin = Unrestricted } }
  | LINEAR; name = lower_name; COLON; t = ty_needs
    { { fld_name = name; fld_ty = t; fld_lin = Linear } }
  | AFFINE; name = lower_name; COLON; t = ty_needs
    { { fld_name = name; fld_ty = t; fld_lin = Affine } }

param:
  | name = soft_lower_name; COLON; t = ty_needs
    { { param_name = name; param_ty = Some t; param_lin = Unrestricted } }
  | name = soft_lower_name
    { { param_name = name; param_ty = None; param_lin = Unrestricted } }
  | UNDERSCORE
    { { param_name = mk_name "_" $loc; param_ty = None; param_lin = Unrestricted } }
  | LINEAR; name = soft_lower_name; COLON; t = ty_needs
    { { param_name = name; param_ty = Some t; param_lin = Linear } }
  | AFFINE; name = soft_lower_name; COLON; t = ty_needs
    { { param_name = name; param_ty = Some t; param_lin = Affine } }

(* ---- Expressions ---- *)

block_body:
  | es = nonempty_list(block_expr)
    { fold_letq es (mk_span ($loc)) }

block_expr:
  | LET; p = simple_pattern; ty = option(type_annot); EQUALS; e = expr
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Unrestricted; bind_expr = e },
            mk_span ($loc)) }
  | LINEAR; LET; p = simple_pattern; ty = option(type_annot); EQUALS; e = expr
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Linear; bind_expr = e },
            mk_span ($loc)) }
  | AFFINE; LET; p = simple_pattern; ty = option(type_annot); EQUALS; e = expr
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Affine; bind_expr = e },
            mk_span ($loc)) }
  | GHOST; LET; p = simple_pattern; ty = option(type_annot); EQUALS; e = expr
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Ghost; bind_expr = e },
            mk_span ($loc)) }
  | LET; QUESTION; p = simple_pattern; EQUALS; e = expr
    { ELetQ (p, e, EBlock ([], mk_span ($loc)), mk_span ($loc)) }
  (* Stops at the `:`: the rule exists only to report this error, and parsing
     the type made it ambiguous with a statement after a bare annotation (4 of
     the grammar's shift/reduce conflicts, and 2 more once a type may end in
     `[p]`).  The caret is unchanged: [type_annot] began at this same COLON. *)
  | LET; QUESTION; _p = simple_pattern; COLON
    { error_raise
        "A `let?` binding can't have a type annotation — its type is inferred \
         from the `Ok` payload of the `Result` on the right."
        (Some "let? name = result_expr")
        $startpos($4) }
  | LET; QUESTION; _p = simple_pattern; error
    { error_raise
        "I was expecting `=` in the let? binding here:"
        (Some "let? name = result_expr")
        $startpos($4) }
  | LET; STAR; p = simple_pattern; EQUALS; e = expr
    { ELetStar (p, e, EBlock ([], mk_span ($loc)), mk_span ($loc)) }
  (* Stops at the `:`: the rule exists only to report this error, and parsing
     the type made it ambiguous with a statement after a bare annotation (4 of
     the grammar's shift/reduce conflicts, and 2 more once a type may end in
     `[p]`).  The caret is unchanged: [type_annot] began at this same COLON. *)
  | LET; STAR; _p = simple_pattern; COLON
    { error_raise
        "A `let*` binding can't have a type annotation — its type is \
         inferred from the right-hand side."
        (Some "let* name = expr")
        $startpos($4) }
  | LET; STAR; _p = simple_pattern; error
    { error_raise
        "I was expecting `=` in the let* binding here:"
        (Some "let* name = expr")
        $startpos($4) }
  | LET; _p = simple_pattern; _ty = option(type_annot); error
    { error_raise
        "I was expecting `=` in the let binding here:"
        (Some "let name = expr")
        $startpos($4) }
  | FN; name = lower_name; _lp = LPAREN; params = separated_list(COMMA, fn_param); _rp = RPAREN;
    ret = option(ret_annot); DO; body = block_body; END
    { let simple_params = List.filter_map (function
        | FPNamed fp ->
          Some { param_name = fp.param_name; param_ty = fp.param_ty;
                 param_lin = fp.param_lin }
        | FPPat (PatVar n) ->
          Some { param_name = n; param_ty = None; param_lin = Unrestricted }
        | FPDefault (fp, _) ->
          Some { param_name = fp.param_name; param_ty = fp.param_ty;
                 param_lin = fp.param_lin }
        | FPPat _ -> None) params in
      ELetFn (name, simple_params, ret, body, mk_span ($loc)) }
  | FN; _n = lower_name; LPAREN; _ps = separated_list(COMMA, fn_param); RPAREN; error
    { error_raise
        "I was expecting `do` to start the function body here:"
        (Some "fn name(params) do\n    body\nend")
        $startpos($6) }
  | e = expr { e }


expr:
  | q = bounded_pred { q }
  | e = expr_pipe { e }
  | ASSERT; e = expr %prec prec_assert
    { EAssert (e, mk_span ($loc)) }
  | p = proof_stmt { p }
  | FN; ARROW; body = lambda_body
    { ELam ([], body, mk_span ($loc)) }
  | FN; ps = lambda_params; ARROW; body = lambda_body
    { ELam (ps, body, mk_span ($loc)) }
  | FN; ps = lambda_params; error
    { let params = String.concat " " (List.map (fun p -> p.param_name.txt) ps) in
      let hint = Printf.sprintf "fn %s -> expr" params in
      error_raise
        "I was expecting `->` to start the lambda body here:"
        (Some hint)
        $startpos($3) }
  | IF; cond = expr; DO; t = block_body; ELSE; f = block_body; END
    { EIf (cond, t, f, mk_span ($loc)) }
  | RESTRICT; es = separated_nonempty_list(COMMA, expr); DO; b = block_body; END
    { ERestrict (es, b, mk_span ($loc)) }
  | MOCK; es = separated_nonempty_list(COMMA, expr); WITH; h = expr; DO; b = block_body; END
    { EMock (es, h, b, mk_span ($loc)) }
  | IF; _c = expr; DO; _t = block_body; ELSE; _f = block_body; error
    { error_raise
        "I was expecting `end` to close the if expression here:"
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($7) }
  | IF; _c = expr; DO; _t = block_body; error
    { error_raise
        "March `if` expressions always need an `else` branch:"
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($5) }
  | IF; _c = expr; DO; _t = block_body; ELIF; error
    { error_raise ~code:March_errors.Code.elif_keyword
        "March has no `elif`: an `else if` is a nested `if`, and each `if` \
         needs its own `end`."
        (Some "if a do\n    1\nelse if b do\n    2\nelse\n    3\nend end")
        $startpos($5) }
  | IF; _c = expr; THEN; _t = expr; error
    { error_raise ~code:March_errors.Code.then_keyword
        ~fix:(replace_fix $loc($3) "do")
        "I don't recognize `then` here — March uses do/end blocks instead."
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($3) }
  | IF; _c = expr; error
    { error_raise
        "I was expecting `do` after the condition here:"
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($3) }
  | MATCH; e = expr; DO; option(arm_sep); bs = separated_nonempty_list(arm_sep, branch); END
    { EMatch (e, bs, mk_span ($loc)) }
  (* Split rather than `MATCH; DO; option(arm_sep); ...`: the shared
     [option(arm_sep)] nonterminal (also used by [branch]'s and
     [choose_branch]'s leading separator) merges, via LALR state sharing, the
     epsilon (no-separator) case here with an unrelated derivation elsewhere
     in the automaton — silently losing the epsilon-reduce to a shift for
     nearly every lookahead token and rejecting the single-line, no-separator
     cond form (`match do expr -> body end`). Spelling out both alternatives
     explicitly keeps this production's states out of that shared automaton
     path. See specs/lang/grammar.md §5.3 for the full trace. *)
  | MATCH; DO; bs = separated_nonempty_list(arm_sep, cond_branch); END
    { ECond (bs, mk_span ($loc)) }
  | MATCH; DO; arm_sep; bs = separated_nonempty_list(arm_sep, cond_branch); END
    { ECond (bs, mk_span ($loc)) }
  | MATCH; _e = expr; DO; option(arm_sep); _bs = separated_nonempty_list(arm_sep, branch); error
    { error_raise
        "I was expecting `end` to close the match here:"
        None
        $startpos(_bs) }
  | MATCH; _e = expr; error
    { error_raise
        "I was expecting `do` after the match expression here:"
        (Some "match expr do\n    Pattern -> result\nend")
        $startpos($3) }
  | WITH; bindings = separated_nonempty_list(COMMA, with_binding);
    DO; body = block_body; END
    { build_with bindings body [] (mk_span ($loc)) }
  | WITH; bindings = separated_nonempty_list(COMMA, with_binding);
    DO; body = block_body;
    ELSE; option(arm_sep); else_arms = separated_nonempty_list(arm_sep, branch); END
    { build_with bindings body else_arms (mk_span ($loc)) }

lambda_params:
  | name = soft_lower_name { [{ param_name = name; param_ty = None; param_lin = Unrestricted }] }
  | UNDERSCORE { [{ param_name = mk_name "_" $loc; param_ty = None; param_lin = Unrestricted }] }
  | LPAREN; ps = separated_list(COMMA, param); RPAREN
    { ps }

(** Lambda body: zero or more leading [let] bindings followed by a final expression.
    This mirrors [block_body] but uses a right-recursive rule so it can appear after
    [->] without requiring [do...end] delimiters.  NL tokens are already suppressed
    outside match contexts, so the token stream is flat; the grammar terminates
    greedily: all leading [let]/[linear let] tokens are consumed as bindings, and the
    first non-[let] token starts the final expression. *)
lambda_body:
  | stmts = lambda_stmts; e = expr
    { fold_letq (stmts @ [e]) (mk_span ($loc)) }

lambda_stmts:
  | (* empty *) { [] }
  | LET; p = simple_pattern; ty = option(type_annot); EQUALS; ev = expr; rest = lambda_stmts
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Unrestricted; bind_expr = ev },
            mk_span ($loc)) :: rest }
  | LINEAR; LET; p = simple_pattern; ty = option(type_annot); EQUALS; ev = expr; rest = lambda_stmts
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Linear; bind_expr = ev },
            mk_span ($loc)) :: rest }
  | AFFINE; LET; p = simple_pattern; ty = option(type_annot); EQUALS; ev = expr; rest = lambda_stmts
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Affine; bind_expr = ev },
            mk_span ($loc)) :: rest }
  | GHOST; LET; p = simple_pattern; ty = option(type_annot); EQUALS; ev = expr; rest = lambda_stmts
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Ghost; bind_expr = ev },
            mk_span ($loc)) :: rest }
  | LET; QUESTION; p = simple_pattern; EQUALS; ev = expr; rest = lambda_stmts
    { ELetQ (p, ev, EBlock ([], mk_span ($loc)), mk_span ($loc)) :: rest }
  | LET; STAR; p = simple_pattern; EQUALS; ev = expr; rest = lambda_stmts
    { ELetStar (p, ev, EBlock ([], mk_span ($loc)), mk_span ($loc)) :: rest }

(** Proof hints (the 2026-11-06 proof-hint todos): ghost statements the refinement
    checker reads and erasure removes.  `by`, `calc` and `reveal` are
    keywords; `fuel` is checked by name after `with`. *)
proof_stmt:
  | ASSERT; e = expr; BY; h = proof_hint
    { EProof (PAssertBy (e, h), mk_span ($loc)) }
  | ASSERT; e = expr; BY; name = LOWER_IDENT; EQUALS; value = expr
    { if name <> "witness" then
        error_raise "I was expecting `by witness = expression` here."
          None $startpos(name);
      EProof (PExistsBy (e, value), mk_span ($loc)) }
  | REVEAL; f = expr_field
    { EProof (PReveal f, mk_span ($loc)) }
  | WITH; fuel = LOWER_IDENT; LPAREN; f = expr_field; COMMA; n = INT; RPAREN; DO; body = block_body; END
    { if fuel <> "fuel" then
        error_raise "I was expecting `with fuel(f, N) do … end` here:"
          (Some "with fuel(f, 4) do\n    …\nend") $startpos(fuel);
      EProof (PWithFuel (f, n, [ body ]), mk_span ($loc)) }
  | CALC; DO; e0 = expr_add; steps = nonempty_list(calc_step); END
    { EProof (PCalc (e0, steps), mk_span ($loc)) }

(* A `do … end` hint is an ordinary block expression ([expr_atom]); the
   refinement checker reads its statements. *)
proof_hint:
  | e = expr_app { [ e ] }

calc_step:
  | op = calc_op; rhs = expr_add; h = option(preceded(BY, proof_hint))
    { { cs_op = op; cs_rhs = rhs; cs_hint = Option.value h ~default:[]; cs_span = mk_span ($loc) } }

calc_op:
  | EQEQ { "==" }
  | LT { "<" }
  | LEQ { "<=" }
  | GT { ">" }
  | GEQ { ">=" }

expr_pipe:
  | l = expr_pipe; PIPE_ARROW; r = expr_or
    { EPipe (l, r, mk_span ($loc)) }
  | e = expr_or { e }

expr_or:
  | a = expr_or; OR; b = expr_and { EApp (EVar (mk_name "||" $loc), [a; b], mk_span ($loc)) }
  | e = expr_and { e }

expr_and:
  | a = expr_and; AND; b = expr_cmp { EApp (EVar (mk_name "&&" $loc), [a; b], mk_span ($loc)) }
  | e = expr_cmp { e }

expr_cmp:
  | a = expr_add; EQEQ; b = expr_add { EApp (EVar (mk_name "==" $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; NEQ; b = expr_add { EApp (EVar (mk_name "!=" $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; LT; b = expr_add { EApp (EVar (mk_name "<" $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; GT; b = expr_add { EApp (EVar (mk_name ">" $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; LEQ; b = expr_add { EApp (EVar (mk_name "<=" $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; GEQ; b = expr_add { EApp (EVar (mk_name ">=" $loc), [a; b], mk_span ($loc)) }
  | e = expr_add %prec EQEQ { e }

expr_add:
  | a = expr_add; PLUS;     b = expr_mul { EApp (EVar (mk_name "+"  $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; MINUS;    b = expr_mul { EApp (EVar (mk_name "-"  $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; PLUSPLUS; b = expr_mul { EApp (EVar (mk_name "++" $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; PLUSDOT;  b = expr_mul { EApp (EVar (mk_name "+." $loc), [a; b], mk_span ($loc)) }
  | a = expr_add; MINUSDOT; b = expr_mul { EApp (EVar (mk_name "-." $loc), [a; b], mk_span ($loc)) }
  | e = expr_mul { e }

expr_mul:
  | a = expr_mul; STAR;     b = expr_unary { EApp (EVar (mk_name "*"  $loc), [a; b], mk_span ($loc)) }
  | a = expr_mul; SLASH;    b = expr_unary { EApp (EVar (mk_name "/"  $loc), [a; b], mk_span ($loc)) }
  | a = expr_mul; PERCENT;  b = expr_unary { EApp (EVar (mk_name "%"  $loc), [a; b], mk_span ($loc)) }
  | a = expr_mul; STARDOT;  b = expr_unary { EApp (EVar (mk_name "*." $loc), [a; b], mk_span ($loc)) }
  | a = expr_mul; SLASHDOT; b = expr_unary { EApp (EVar (mk_name "/." $loc), [a; b], mk_span ($loc)) }
  | e = expr_unary { e }

(** Unary operators: -expr, !expr *)
expr_unary:
  | MINUS; e = expr_unary
    { EApp (EVar (mk_name "negate" $loc), [e], mk_span ($loc)) }
  | BANG; e = expr_unary
    { EApp (EVar (mk_name "not" $loc), [e], mk_span ($loc)) }
  | e = expr_app { e }

expr_app:
  | f = expr_field; LPAREN; args = separated_list(COMMA, call_arg); RPAREN
    { EApp (f, args, mk_span ($loc)) }
  | con = UPPER_IDENT; LPAREN; RPAREN
    { ECon (mk_name con $loc, [], mk_span ($loc)) }
  | con = UPPER_IDENT; LPAREN; args = separated_nonempty_list(COMMA, call_arg); RPAREN
    { ECon (mk_name con $loc, args, mk_span ($loc)) }
  | e = expr_field %prec prec_app { e }

(** A call argument. Identical to [expr] except that an inline lambda
    literal (`fn ... -> ...`) gets a body grammar that additionally allows
    bare (non-[let]) statements before the final expression -- like
    [block_body], but without requiring [do...end] delimiters. This is
    safe ONLY in call-argument position because the argument is always
    unambiguously bounded by [,] or [)]; used as the general [expr]
    production (e.g. a [let] RHS embedded in a larger, still-open
    [block_body]), the same relaxation would make the parser unable to
    tell where the lambda's body ends and the enclosing statement sequence
    resumes. *)
call_arg:
  | FN; ps = lambda_params; ARROW; body = call_arg_lambda_body
    { ELam (ps, body, mk_span ($loc)) }
  | FN; ARROW; body = call_arg_lambda_body
    { ELam ([], body, mk_span ($loc)) }
  | e = expr_no_bare_lambda { e }

(** [expr] minus its top-level bare-lambda alternatives (`FN ... ARROW ...`
    with no enclosing delimiter). Used as [call_arg]'s fallback so there is
    exactly one way to parse a bare lambda in call-argument position (via
    [call_arg]'s own alternatives above) -- avoiding a grammar ambiguity
    between this rule and [call_arg]'s dedicated lambda alternatives.
    A parenthesized lambda `(fn ... -> ...)` is unaffected: it still goes
    through [expr] via [expr_atom]'s `LPAREN expr RPAREN`. *)
expr_no_bare_lambda:
  | q = bounded_pred { q }
  | e = expr_pipe { e }
  | ASSERT; e = expr
    { EAssert (e, mk_span ($loc)) }
  | p = proof_stmt { p }
  | IF; cond = expr; DO; t = block_body; ELSE; f = block_body; END
    { EIf (cond, t, f, mk_span ($loc)) }
  | RESTRICT; es = separated_nonempty_list(COMMA, expr); DO; b = block_body; END
    { ERestrict (es, b, mk_span ($loc)) }
  | MOCK; es = separated_nonempty_list(COMMA, expr); WITH; h = expr; DO; b = block_body; END
    { EMock (es, h, b, mk_span ($loc)) }
  | IF; cond = expr; THEN; t = expr; ELSE; f = expr
    { EIf (cond, t, f, mk_span ($loc)) }
  | IF; _c = expr; DO; _t = block_body; ELSE; _f = block_body; error
    { error_raise
        "I was expecting `end` to close the if expression here:"
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($7) }
  | IF; _c = expr; DO; _t = block_body; error
    { error_raise
        "March `if` expressions always need an `else` branch:"
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($5) }
  | IF; _c = expr; DO; _t = block_body; ELIF; error
    { error_raise ~code:March_errors.Code.elif_keyword
        "March has no `elif`: an `else if` is a nested `if`, and each `if` \
         needs its own `end`."
        (Some "if a do\n    1\nelse if b do\n    2\nelse\n    3\nend end")
        $startpos($5) }
  | IF; _c = expr; THEN; _t = expr; error
    { error_raise ~code:March_errors.Code.then_keyword
        ~fix:(replace_fix $loc($3) "do")
        "I don't recognize `then` here -- March uses do/end blocks instead."
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($3) }
  | IF; _c = expr; error
    { error_raise
        "I was expecting `do` after the condition here:"
        (Some "if cond do\n    expr1\nelse\n    expr2\nend")
        $startpos($3) }
  | MATCH; e = expr; DO; option(arm_sep); bs = separated_nonempty_list(arm_sep, branch); END
    { EMatch (e, bs, mk_span ($loc)) }
  (* Split rather than `MATCH; DO; option(arm_sep); ...`: the shared
     [option(arm_sep)] nonterminal (also used by [branch]'s and
     [choose_branch]'s leading separator) merges, via LALR state sharing, the
     epsilon (no-separator) case here with an unrelated derivation elsewhere
     in the automaton — silently losing the epsilon-reduce to a shift for
     nearly every lookahead token and rejecting the single-line, no-separator
     cond form (`match do expr -> body end`). Spelling out both alternatives
     explicitly keeps this production's states out of that shared automaton
     path. See specs/lang/grammar.md §5.3 for the full trace. *)
  | MATCH; DO; bs = separated_nonempty_list(arm_sep, cond_branch); END
    { ECond (bs, mk_span ($loc)) }
  | MATCH; DO; arm_sep; bs = separated_nonempty_list(arm_sep, cond_branch); END
    { ECond (bs, mk_span ($loc)) }
  | MATCH; _e = expr; DO; option(arm_sep); _bs = separated_nonempty_list(arm_sep, branch); error
    { error_raise
        "I was expecting `end` to close the match here:"
        None
        $startpos(_bs) }
  | MATCH; _e = expr; error
    { error_raise
        "I was expecting `do` after the match expression here:"
        (Some "match expr do\n    Pattern -> result\nend")
        $startpos($3) }
  | WITH; bindings = separated_nonempty_list(COMMA, with_binding);
    DO; body = block_body; END
    { build_with bindings body [] (mk_span ($loc)) }
  | WITH; bindings = separated_nonempty_list(COMMA, with_binding);
    DO; body = block_body;
    ELSE; option(arm_sep); else_arms = separated_nonempty_list(arm_sep, branch); END
    { build_with bindings body else_arms (mk_span ($loc)) }

call_arg_lambda_body:
  | stmts = nonempty_list(call_arg_lambda_stmt)
    { fold_letq stmts (mk_span ($loc)) }

call_arg_lambda_stmt:
  | LET; p = simple_pattern; ty = option(type_annot); EQUALS; ev = expr
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Unrestricted; bind_expr = ev },
            mk_span ($loc)) }
  | LINEAR; LET; p = simple_pattern; ty = option(type_annot); EQUALS; ev = expr
    { ELet ({ bind_pat = p; bind_ty = ty; bind_lin = Linear; bind_expr = ev },
            mk_span ($loc)) }
  | LET; QUESTION; p = simple_pattern; EQUALS; ev = expr
    { ELetQ (p, ev, EBlock ([], mk_span ($loc)), mk_span ($loc)) }
  | LET; STAR; p = simple_pattern; EQUALS; ev = expr
    { ELetStar (p, ev, EBlock ([], mk_span ($loc)), mk_span ($loc)) }
  | e = expr { e }

(** Field access: x.name — left-recursive for chained access: x.y.z
    Contextual keywords (send) are allowed as field names to support Chan.send(…). *)
expr_field:
  | e = expr_field; DOT; name = lower_name
    { EField (e, name, mk_span ($loc)) }
  | e = expr_field; DOT; name = upper_name
    (* Module chain access: A.B.c or A.B.C — upper segments are sub-module names *)
    { EField (e, name, mk_span ($loc)) }
  | e = expr_field; DOT; SEND
    (* Allow `send` keyword as a field/method name: Chan.send(…) *)
    { EField (e, mk_name "send" $loc, mk_span ($loc)) }
  | e = expr_field; DOT; CHOOSE
    (* Allow `choose` keyword as a field/method name: Chan.choose(…) *)
    { EField (e, mk_name "choose" $loc, mk_span ($loc)) }
  | e = expr_field; DOT; OFFER
    (* Allow `offer` keyword as a field/method name: Chan.offer(…) *)
    { EField (e, mk_name "offer" $loc, mk_span ($loc)) }
  | e = expr_atom { e }

expr_atom:
  | n = INT { ELit (LitInt n, mk_span ($loc)) }
  | f = FLOAT { ELit (LitFloat f, mk_span ($loc)) }
  | s = STRING { ELit (LitString s, mk_span ($loc)) }
  (* String interpolation: "hello ${name}!" *)
  | prefix = INTERP_START; parts = interp_parts
    { let sp = mk_span ($loc) in
      desugar_interp (ELit (LitString prefix, sp)) parts sp }
  (* Sigil expressions: ~H"...", ~H"""...""", ~H"hello ${name}" *)
  | c = SIGIL_PREFIX; s = STRING
    { ESigil (c, ELit (LitString s, mk_span ($loc)), mk_span ($loc)) }
  | c = SIGIL_PREFIX; prefix = INTERP_START; parts = interp_parts
    { let sp = mk_span ($loc) in
      ESigil (c, desugar_interp (ELit (LitString prefix, sp)) parts sp, sp) }
  | b = BOOL { ELit (LitBool b, mk_span ($loc)) }
  | a = ATOM; LPAREN; args = separated_list(COMMA, expr); RPAREN
    { EAtom (a, args, mk_span ($loc)) }
  | a = ATOM %prec prec_atom
    { EAtom (a, [], mk_span ($loc)) }
  | id = LOWER_IDENT { EVar (mk_name id $loc) }
  (* `_` as an expression: the refinement-value placeholder inside a
     refinement predicate `{ T | _ > 0 }`.  Elsewhere it resolves to an
     unbound variable `_` and is rejected in the typechecker. *)
  | UNDERSCORE       { EVar (mk_name "_" $loc) }
  | TAG              { EVar (mk_name "tag" $loc) }
  | con = UPPER_IDENT %prec prec_atom
    { ECon (mk_name con $loc, [], mk_span ($loc)) }
  | QUESTION; id = LOWER_IDENT
    { EHole (Some (mk_name id $loc), mk_span ($loc)) }
  | QUESTION %prec prec_hole
    { EHole (None, mk_span ($loc)) }
  | LPAREN; e = expr; RPAREN { e }
  | LPAREN; e = expr; COMMA; es = separated_nonempty_list(COMMA, expr); RPAREN
    { ETuple (e :: es, mk_span ($loc)) }
  | LPAREN; RPAREN { ETuple ([], mk_span ($loc)) }
  (* Same three forms opened by a statement-leading `(` (see [LPAREN_STMT]).
     Deliberately absent from the call rule above: that is what stops
     `let _ = a`⏎`()` from parsing as the single binding `let _ = a()`. *)
  | LPAREN_STMT; e = expr; RPAREN { e }
  | LPAREN_STMT; e = expr; COMMA; es = separated_nonempty_list(COMMA, expr); RPAREN
    { ETuple (e :: es, mk_span ($loc)) }
  | LPAREN_STMT; RPAREN { ETuple ([], mk_span ($loc)) }
  | DO; body = block_body; END { body }
  (* List comprehension: [expr for pat in expr] or [expr for pat in expr, pred] *)
  | LBRACKET; body = expr; FOR; pat = pattern; IN; src = expr; RBRACKET
    { let sp = mk_span ($loc) in
      desugar_list_comp body pat src None sp }
  | LBRACKET; body = expr; FOR; pat = pattern; IN; src = expr; COMMA; pred = expr; RBRACKET
    { let sp = mk_span ($loc) in
      desugar_list_comp body pat src (Some pred) sp }
  (* List literals: [1, 2, 3]  →  Cons(1, Cons(2, Cons(3, Nil))) *)
  | LBRACKET; RBRACKET
    { ECon (mk_name "Nil" $loc, [], mk_span ($loc)) }
  | LBRACKET; elems = separated_nonempty_list(COMMA, expr); RBRACKET
    { let sp = mk_span ($loc) in
      List.fold_right
        (fun e acc -> ECon (mk_name "Cons" $loc, [e; acc], sp))
        elems
        (ECon (mk_name "Nil" $loc, [], sp)) }
  (* Record literal: { x = 1, y = 2 } *)
  | LBRACE; fields = separated_nonempty_list(COMMA, record_field_expr); RBRACE
    { ERecord (fields, mk_span ($loc)) }
  (* Record update: { state with count: state.count + 1 } *)
  | LBRACE; base = expr; WITH; updates = separated_nonempty_list(COMMA, record_field_expr); RBRACE
    { ERecordUpdate (base, updates, mk_span ($loc)) }
  (* Actor primitives *)
  | SPAWN; LPAREN; e = expr; RPAREN
    { ESpawn (e, mk_span ($loc)) }
  (* spawn(Actor, a, b): the trailing arguments are the actor's `init`
     parameters (D24).  Carried as the actor-name constructor's args — see
     the ESpawn comment in ast.ml. *)
  | SPAWN; LPAREN; e = expr; COMMA; args = separated_nonempty_list(COMMA, expr); RPAREN
    { let sp = mk_span ($loc) in
      (match e with
       | ECon (n, [], csp) -> ESpawn (ECon (n, args, csp), sp)
       | EVar n -> ESpawn (ECon (n, args, n.span), sp)
       | _ ->
         error_raise
           "`spawn` with `init` arguments needs the actor's name written directly:"
           (Some "spawn(Worker, config, 3)")
           $startpos(e)) }
  | SEND; LPAREN; cap = expr; COMMA; msg = expr; RPAREN
    { ESend (cap, msg, mk_span ($loc)) }
  (* Debugger: dbg() unconditional pause; dbg(expr) conditional/trace *)
  | DBG; LPAREN; RPAREN
    { EDbg (None, mk_span ($loc)) }
  | DBG; LPAREN; e = expr; RPAREN
    { EDbg (Some e, mk_span ($loc)) }
  (* Contextual keywords usable as variable names in expressions *)
  | STATE { EVar (mk_name "state" $loc) }

record_field_pat:
  | name = lower_name; COLON; p = pattern { (name, p) }
  | name = lower_name                     { (name, PatVar name) }

record_field_expr:
  | name = lower_name; COLON; e = expr { (name, e) }

(** Interpolation parts after the opening INTERP_START. *)
interp_parts:
  | e = expr; suffix = INTERP_END         { [(e, suffix)] }
  | e = expr; mid = INTERP_MID; rest = interp_parts { (e, mid) :: rest }

%inline arm_sep:
  | NL { () }
  | PIPE { () }

branch:
  | p = pattern; guard = option(when_guard); ARROW; e = block_body
    { { branch_pat = p; branch_guard = guard; branch_body = e } }
  | _p = pattern; _guard = option(when_guard); error
    { error_raise
        "I was expecting `->` in the match arm here:"
        (Some "Pattern -> result")
        $startpos($3) }

with_binding:
  | pat = pattern; GETS; e = expr
    { (pat, e) }

cond_branch:
  | e = expr; ARROW; body = block_body
    { (e, body) }
  | UNDERSCORE; ARROW; body = block_body
    { (ELit (LitBool true, mk_span ($loc($1))), body) }

(* ---- Patterns ---- *)

(** Qualified constructor name for patterns: either a bare UPPER_IDENT or
    a TypeName.CtorName two-segment form for disambiguation.
    The DOT-lookahead is conflict-free because DOT is not in follow(qualified_upper):
    qualified_upper only appears before LPAREN or at the end of a pattern, so
    seeing DOT after the first UPPER_IDENT always means shift (second alternative). *)
qualified_upper:
  | con = UPPER_IDENT
    { mk_name con $loc }
  | con1 = UPPER_IDENT; DOT; con2 = UPPER_IDENT
    { mk_name (con1 ^ "." ^ con2) $loc }

(* An as-pattern layer wrapping the ordinary pattern forms.  Written as
   `pattern_no_as AS lower_name` rather than left-recursively on `pattern`
   so that `p as a as b` is a parse error rather than a silent nesting, and
   so no precedence declaration is needed for AS.  Uses `lower_name`, not
   `soft_lower_name`: `soft_lower_name` accepts AS itself as an identifier
   (parser.mly:1491), and allowing `x as as` buys nothing. *)
pattern:
  | p = pattern_no_as; AS; n = lower_name
    { PatAs (p, n, mk_span ($loc)) }
  | p = pattern_no_as { p }

(* Or-patterns: `1 | 2 | 3`.  PIPE is also `arm_sep` (parser.mly:1409), but
   an arm separator only ever follows a COMPLETE branch — one that has
   already consumed its ARROW and body — so LR(1) distinguishes the two uses
   without a conflict.  Verified: adding this production leaves menhir's
   conflict count unchanged (it was 9 then; 7 since 2026-10-08, counted with
   `menhir --explain` on this file). *)
pattern_no_as:
  | p = pattern_alt; PIPE; ps = separated_nonempty_list(PIPE, pattern_alt)
    { PatOr (p :: ps, mk_span ($loc)) }
  | p = pattern_alt { p }

pattern_alt:
  | con = qualified_upper; LPAREN; ps = separated_nonempty_list(COMMA, pattern); RPAREN
    { PatCon (con, ps) }
  | con = qualified_upper
    { PatCon (con, []) }
  | a = ATOM; LPAREN; ps = separated_nonempty_list(COMMA, pattern); RPAREN
    { PatAtom (a, ps, mk_span ($loc)) }
  | a = ATOM
    { PatAtom (a, [], mk_span ($loc)) }
  | p = simple_pattern { p }

simple_pattern:
  (* Record pattern: { x, y: p }.  This production places no restriction on
     which fields, or how many, appear.  In a match arm (and, transitively, a
     function parameter that dispatches through one), `infer_pattern`
     (typecheck.ml) drives the pattern's field types from the scrutinee's
     EXPECTED record type when one is known, so the field list is open: `{ x }`
     matches any record with an `x` field, whatever else it has, and naming a
     field the record lacks is an `unknown_record_field` error. Without a known
     expected type (an unannotated `let` pattern, or a bare pattern used
     directly as a function parameter — this grammar position has no
     annotation slot) `infer_pattern` falls back to synthesizing a CLOSED
     `TRecord` from just the fields named here, and since March records
     require exact field-set equality to unify (no width subtyping), such a
     pattern must name every field of the record it matches. Punned `{ x }`
     is shorthand for `{ x: x }`, mirroring the record-literal shorthand. *)
  | LBRACE; fields = separated_nonempty_list(COMMA, record_field_pat); RBRACE
    { PatRecord (fields, mk_span ($loc)) }
  | UNDERSCORE { PatWild (mk_span ($loc)) }
  | id = soft_lower_name { PatVar id }
  | n = INT { PatLit (LitInt n, mk_span ($loc)) }
  | MINUS; n = INT { PatLit (LitInt (-n), mk_span ($loc)) }
  | f = FLOAT { PatLit (LitFloat f, mk_span ($loc)) }
  | MINUS; f = FLOAT { PatLit (LitFloat (-.f), mk_span ($loc)) }
  | s = STRING { PatLit (LitString s, mk_span ($loc)) }
  | b = BOOL { PatLit (LitBool b, mk_span ($loc)) }
  | LPAREN; p = pattern; RPAREN { p }
  | LPAREN; p = pattern; COMMA; ps = separated_nonempty_list(COMMA, pattern); RPAREN
    { PatTuple (p :: ps, mk_span ($loc)) }
  (* A match arm may begin on a fresh line with a parenthesised/tuple pattern,
     in which case the token filter has already retagged the `(` as
     [LPAREN_STMT] (the previous arm's body ended in a value-ending token).
     Patterns have no call form, so accepting both spellings here is
     unambiguous. *)
  | LPAREN_STMT; p = pattern; RPAREN { p }
  | LPAREN_STMT; p = pattern; COMMA; ps = separated_nonempty_list(COMMA, pattern); RPAREN
    { PatTuple (p :: ps, mk_span ($loc)) }
  (* List literal patterns: []  →  Nil,  [a, b]  →  Cons(a, Cons(b, Nil)) *)
  | LBRACKET; RBRACKET
    { PatCon (mk_name "Nil" $loc, []) }
  | LBRACKET; ps = separated_nonempty_list(COMMA, pattern); RBRACKET
    { List.fold_right
        (fun p acc -> PatCon (mk_name "Cons" $loc, [p; acc]))
        ps
        (PatCon (mk_name "Nil" $loc, [])) }

(* ---- Names ---- *)

lower_name:
  | id = LOWER_IDENT { mk_name id $loc }
  | TAG              { mk_name "tag" $loc }

(** Like lower_name but also accepts certain keywords that are commonly
    used as variable / parameter names (e.g. `state` in actor code).
    Use this in binding positions — params, patterns, let bindings — so
    that `fn (state, event, payload) -> …` parses without errors. *)
soft_lower_name:
  | id = LOWER_IDENT  { mk_name id $loc }
  | STATE             { mk_name "state"    $loc }
  | INIT              { mk_name "init"     $loc }
  | INIT_PAREN        { mk_name "init"     $loc }
  | LOOP              { mk_name "loop"     $loc }
  | ON                { mk_name "on"       $loc }
  | PROTOCOL          { mk_name "protocol" $loc }
  | APP               { mk_name "app"      $loc }
  | AS                { mk_name "as"       $loc }
  | WITH              { mk_name "with"     $loc }
  | WHEN              { mk_name "when"     $loc }
  | USE               { mk_name "use"      $loc }
  | IN                { mk_name "in"       $loc }
  | FOR               { mk_name "for"      $loc }
  | TAG               { mk_name "tag"      $loc }

upper_name:
  | id = UPPER_IDENT { mk_name id $loc }

expr_eof:
  | e = expr; EOF { e }

repl_input:
  | d = decl; EOF { March_ast.Ast.ReplDecl d }
  | LET; QUESTION; p = simple_pattern; EQUALS; e = expr; EOF
    { March_ast.Ast.ReplLetQ (p, e) }
  | LET; STAR; p = simple_pattern; EQUALS; e = expr; EOF
    { March_ast.Ast.ReplLetStar (p, e) }
  | e = expr; EOF { March_ast.Ast.ReplExpr e }
  | EOF           { March_ast.Ast.ReplEOF }
  (* Hint: `name = expr` looks like an assignment but should be `let name = expr`.
     This rule must come last so that valid decls/exprs are preferred above. *)
  | name = LOWER_IDENT; EQUALS
    { error_raise
        (Printf.sprintf
           "unexpected `%s = ...` — did you mean `let %s = ...`?" name name)
        (Some (Printf.sprintf "let %s = expr" name))
        $startpos($2) }

(** Parse a sequence of zero or more declarations and expressions, then EOF.
    Used by the browser REPL so multi-item inputs work:
        actor Counter do ... end
        let pid = spawn(Counter)
        send(pid, Inc(5))
        send(pid, Get())
        run_until_idle()
    Both declarations and bare expressions may appear in any order. *)
repl_sequence:
  | EOF { [] }
  | d = decl; rest = repl_sequence { March_ast.Ast.ReplDecl d :: rest }
  | LET; QUESTION; p = simple_pattern; EQUALS; e = expr; rest = repl_sequence
    { March_ast.Ast.ReplLetQ (p, e) :: rest }
  | LET; STAR; p = simple_pattern; EQUALS; e = expr; rest = repl_sequence
    { March_ast.Ast.ReplLetStar (p, e) :: rest }
  | e = expr; rest = repl_sequence { March_ast.Ast.ReplExpr e :: rest }
