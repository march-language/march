(** Html_dps -- destination-passing rendering of `~H` templates (native only).

    A `~H` template lowers to one [html_render] call that returns an IOList
    (Lower_expr, Lower_state.html_render_native).  A page built from partials
    -- functions returning templates, nested with `${child(x)}` or
    `${IOList.from_list(List.map(xs, fn x -> child(x)))}` -- therefore builds
    a tree: every partial allocates its own String and leaf, every list a
    chain of cells, and `IOList.to_string` walks the whole tree, copies it
    and frees every node.

    This pass gives each function whose result is a template an
    [f$hb(hb, ...)] variant that appends its output to a render buffer
    ([hb_new] / [hb_render] / [hb_finish], march_extras.c) and returns Unit.
    Inside an [f$hb] (and in the per-list loops it generates), a hole whose
    value is
      - a direct call of another such function, [g(args)], becomes
        [g$hb(hb, args)] at the hole's position, and
      - [IOList.from_list(List.map(xs, lam))] over a lambda whose body is a
        template becomes a loop appending [lam]'s body for each element,
    so a whole page renders into ONE String, written once, with no tree to
    build, walk or free.  Any other IOList hole is copied in (correct, just
    not faster).  An [f] whose [f$hb] splices anything is rewritten to
      [let hb = hb_new() in f$hb(hb, ...); hb_finish(hb)]
    and returns a single-leaf IOList, which [IOList.to_string] shares without
    copying.

    Evaluation order.  Splicing moves a hole's computation from its `let` to
    its position in the template.  That is only done when no two effectful
    computations swap: a moved computation may pass a later `let` only if
    one of the two is pure ([Purity]), and two moved computations may swap
    only if one of them is pure.  A computation is never moved across a
    [case] (it might then not run at all on some branch), and the hole
    variable must be bound once and used once.

    Off with [--disable-pass html-dps] (or MARCH_DISABLE_PASS=html-dps). *)

module SS = Set.Make (String)

let iolist_ty = Tir.TCon ("IOList", [])
let is_iolist = function Tir.TCon ("IOList", []) -> true | _ -> false
let unit_e = Tir.EAtom (Tir.ALit (March_ast.Ast.LitAtom "unit"))
let mk_var name ty = { Tir.v_name = name; v_ty = ty; v_lin = Tir.Unr }

let counter = ref 0
let fresh base = incr counter; Printf.sprintf "%s$hb%d" base !counter

let hb_suffix = "$hb"
let hb_name f = f ^ hb_suffix

let is_render (v : Tir.var) = v.Tir.v_name = "html_render"
let is_from_list (v : Tir.var) = v.Tir.v_name = "IOList.from_list"
let is_list_map (v : Tir.var) =
  String.length v.Tir.v_name > 9 && String.sub v.Tir.v_name 0 9 = "List.map$"
  && not (String.length v.Tir.v_name > 13 && String.sub v.Tir.v_name 0 13 = "List.map$dps$")

let atom_ty : Tir.atom -> Tir.ty = function
  | Tir.AVar v -> v.Tir.v_ty
  | Tir.ALit (March_ast.Ast.LitInt _) -> Tir.TInt
  | Tir.ALit (March_ast.Ast.LitString _) -> Tir.TString
  | Tir.ALit (March_ast.Ast.LitBool _) -> Tir.TBool
  | Tir.ALit (March_ast.Ast.LitFloat _) -> Tir.TFloat
  | Tir.ALit (March_ast.Ast.LitAtom _) -> Tir.TUnit
  | Tir.ADefRef _ -> Tir.TUnit

(* ── Occurrence and binder counts ─────────────────────────────────────── *)

let count_uses (body : Tir.expr) : (string, int) Hashtbl.t * (string, int) Hashtbl.t =
  let uses = Hashtbl.create 64 and binds = Hashtbl.create 64 in
  let bump t n = Hashtbl.replace t n (1 + Option.value ~default:0 (Hashtbl.find_opt t n)) in
  let atom = function Tir.AVar v -> bump uses v.Tir.v_name | _ -> () in
  let bind (v : Tir.var) = bump binds v.Tir.v_name in
  let rec go = function
    | Tir.EAtom a | Tir.EField (a, _) | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
    | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a -> atom a
    | Tir.EApp (_, args) | Tir.ETuple args | Tir.EAlloc (_, args)
    | Tir.EStackAlloc (_, args) -> List.iter atom args
    | Tir.ECallPtr (f, args) -> atom f; List.iter atom args
    | Tir.ELet (v, a, b) -> bind v; go a; go b
    | Tir.ELetRec (fns, b) ->
      List.iter (fun (fd : Tir.fn_def) ->
          List.iter bind fd.Tir.fn_params; go fd.Tir.fn_body) fns;
      go b
    | Tir.ECase (a, brs, d) ->
      atom a;
      List.iter (fun (br : Tir.branch) -> List.iter bind br.Tir.br_vars; go br.Tir.br_body) brs;
      Option.iter go d
    | Tir.ERecord fs -> List.iter (fun (_, a) -> atom a) fs
    | Tir.EUpdate (a, fs) -> atom a; List.iter (fun (_, a) -> atom a) fs
    | Tir.EReuse (a, _, args) -> atom a; List.iter atom args
    | Tir.ESeq (a, b) -> go a; go b
    | Tir.EAllocHole (tok, _, args, _) -> Option.iter atom tok; List.iter atom args
    | Tir.ESetField (a, _, b) -> atom a; atom b
  in
  go body;
  (uses, binds)

(* Every name bound in [fn] (parameters, lets, case and letrec binders). *)
let locals_of (fn : Tir.fn_def) : SS.t =
  let s = ref (List.fold_left (fun s (p : Tir.var) -> SS.add p.Tir.v_name s)
                 SS.empty fn.Tir.fn_params) in
  let add (v : Tir.var) = s := SS.add v.Tir.v_name !s in
  let rec go = function
    | Tir.ELet (v, a, b) -> add v; go a; go b
    | Tir.ELetRec (fns, b) ->
      List.iter (fun (fd : Tir.fn_def) -> List.iter add fd.Tir.fn_params; go fd.Tir.fn_body) fns;
      go b
    | Tir.ECase (_, brs, d) ->
      List.iter (fun (br : Tir.branch) -> List.iter add br.Tir.br_vars; go br.Tir.br_body) brs;
      Option.iter go d
    | Tir.ESeq (a, b) -> go a; go b
    | _ -> ()
  in
  go fn.Tir.fn_body;
  !s

(* ── Which functions render ─────────────────────────────────────────────── *)

(* [body] is a chain of lets and statements ending in [r], which it uses
   only there: what a render bracketed by trailing work looks like, e.g.
   Bastion's capability tracking around a closure body:
     let r = card(it) in let _ = cap_restore(saved) in r *)
let rec ends_in (r : string) (e : Tir.expr) : bool =
  match e with
  | Tir.EAtom (Tir.AVar v) -> v.Tir.v_name = r
  | Tir.ELet (_, _, b) | Tir.ESeq (_, b) -> ends_in r b
  | _ -> false

let returns_after (r : Tir.var) (body : Tir.expr) : bool =
  ends_in r.Tir.v_name body
  && Hashtbl.find_opt (fst (count_uses body)) r.Tir.v_name = Some 1

(* [body] with its final [r] replaced by unit. *)
let rec drop_final (e : Tir.expr) : Tir.expr =
  match e with
  | Tir.ELet (x, a, b) -> Tir.ELet (x, a, drop_final b)
  | Tir.ESeq (a, b) -> Tir.ESeq (a, drop_final b)
  | _ -> unit_e

(* Every tail of [e] is a template: an html_render, a call of a known
   rendering function, or a diverging panic. *)
let rec tails_render (cands : SS.t) (e : Tir.expr) : bool =
  match e with
  | Tir.ELet (r, a, b) when returns_after r b && tails_render cands a -> true
  | Tir.EApp (f, _) when is_render f -> true
  | Tir.EApp (f, _) when SS.mem f.Tir.v_name cands -> true
  | Tir.EApp (f, _) when f.Tir.v_name = "panic" -> true
  | Tir.ELet (_, _, b) | Tir.ESeq (_, b) -> tails_render cands b
  | Tir.ECase (_, brs, d) ->
    List.for_all (fun (br : Tir.branch) -> tails_render cands br.Tir.br_body) brs
    && (match d with Some e -> tails_render cands e | None -> true)
  | _ -> false

let candidates (m : Tir.tir_module) : SS.t =
  let init = List.fold_left (fun s (fd : Tir.fn_def) ->
      if is_iolist fd.Tir.fn_ret_ty && fd.Tir.fn_kind = Tir.FnNormal
      then SS.add fd.Tir.fn_name s else s) SS.empty m.Tir.tm_fns in
  let by_name = Hashtbl.create 64 in
  List.iter (fun (fd : Tir.fn_def) -> Hashtbl.replace by_name fd.Tir.fn_name fd) m.Tir.tm_fns;
  let rec fix s =
    let s' = SS.filter (fun n -> tails_render s (Hashtbl.find by_name n).Tir.fn_body) s in
    if SS.equal s s' then s else fix s'
  in
  fix init

(* ── Splicable hole shapes ─────────────────────────────────────────────── *)

type shape =
  | Direct of (Tir.expr -> Tir.expr) * Tir.var * Tir.atom list
    (* the let chain around the call (applied to its replacement), callee, args *)
  | Loop of (Tir.expr -> Tir.expr) * Tir.fn_def * Tir.atom
    (* the let chain before the map (lambda binding removed), lambda, list *)
  | Inline of Tir.expr
    (* any other expression whose tails all render: an if/case over
       templates, or a let block ending in one (what `.march.html`
       lowering emits for {#if} and slot fragments); rendered in place *)

(* [rhs] = let-chain ending in [g(args)], g a rendering function. *)
let rec direct_shape cands (rhs : Tir.expr) : ((Tir.expr -> Tir.expr) * Tir.var * Tir.atom list) option =
  match rhs with
  | Tir.EApp (g, args) when SS.mem g.Tir.v_name cands -> Some ((fun e -> e), g, args)
  | Tir.ELet (x, e1, e2) ->
    (match direct_shape cands e2 with
     | Some (wrap, g, args) -> Some ((fun e -> Tir.ELet (x, e1, wrap e)), g, args)
     | None -> None)
  | _ -> None

(* [rhs] = let t2 = (chain ending in List.map(xs, f), f = letrec[lam] in lam)
           in IOList.from_list(t2) *)
let loop_shape cands (rhs : Tir.expr) : ((Tir.expr -> Tir.expr) * Tir.fn_def * Tir.atom) option =
  match rhs with
  | Tir.ELet (t2, inner, Tir.EApp (fl, [ Tir.AVar t2' ]))
    when is_from_list fl && t2'.Tir.v_name = t2.Tir.v_name ->
    let lam = ref None in
    let rec chain e =
      match e with
      | Tir.EApp (mp, [ xs; Tir.AVar f ]) when is_list_map mp ->
        (match !lam with
         | Some (fv, ld) when fv = f.Tir.v_name -> Some ((fun e -> e), ld, xs)
         | _ -> None)
      | Tir.ELet (fv, Tir.ELetRec ([ ld ], Tir.EAtom (Tir.AVar l)), body)
        when l.Tir.v_name = ld.Tir.fn_name && !lam = None ->
        lam := Some (fv.Tir.v_name, ld);
        chain body       (* the lambda binding is dropped *)
      | Tir.ELet (x, e1, body) ->
        (match chain body with
         | Some (wrap, ld, xs) -> Some ((fun e -> Tir.ELet (x, e1, wrap e)), ld, xs)
         | None -> None)
      | _ -> None
    in
    (match chain inner with
     | Some (wrap, ld, xs)
       when List.length ld.Tir.fn_params = 1
            && is_iolist ld.Tir.fn_ret_ty
            && tails_render cands ld.Tir.fn_body -> Some (wrap, ld, xs)
     | _ -> None)
  | _ -> None

(* ── The transformation ────────────────────────────────────────────────── *)

type ctx = {
  cands     : SS.t;
  impure    : Purity.StringSet.t;
  top_level : Defun.StringSet.t;
  uses      : (string, int) Hashtbl.t;
  binds     : (string, int) Hashtbl.t;
  locals    : SS.t;
  owner     : string;
  extra     : Tir.fn_def list ref;   (* generated loops, slots, specialisations *)
  spliced   : bool ref;
  by_name   : (string, Tir.fn_def) Hashtbl.t;
  slot_subst : (string * Tir.expr) list;
    (* in a slot specialisation: the slot parameter, and what its hole emits *)
}

(* Purity as [Purity.is_pure_ext], except that List.map and IOList.from_list
   are pure in themselves: List.map only calls its closure, and a lambda's
   body is checked where it is defined (the ELetRec), so a template that
   maps a pure partial over a list is pure. *)
let rec pure_with impure (e : Tir.expr) : bool =
  match e with
  | Tir.EApp (f, _) when is_list_map f || is_from_list f -> true
  | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> pure_with impure a && pure_with impure b
  | Tir.ELetRec (fns, b) ->
    List.for_all (fun (fd : Tir.fn_def) -> pure_with impure fd.Tir.fn_body) fns
    && pure_with impure b
  (* A tuple match is exhaustive with its one branch; the default the
     compiler adds (`panic("non-exhaustive pattern match")`) never runs, so
     it doesn't make the match effectful. *)
  | Tir.ECase (_, [ br ], Some (Tir.EApp (p, _)))
    when p.Tir.v_name = "panic"
         && String.length br.Tir.br_tag >= 6 && String.sub br.Tir.br_tag 0 6 = "$Tuple" ->
    pure_with impure br.Tir.br_body
  | Tir.ECase (_, brs, d) ->
    List.for_all (fun (br : Tir.branch) -> pure_with impure br.Tir.br_body) brs
    && (match d with Some e -> pure_with impure e | None -> true)
  | _ -> Purity.is_pure_ext impure e

let impure_fns (m : Tir.tir_module) : Purity.StringSet.t =
  let spent = Hashtbl.create 1024 in
  let done_ r = Reuse_probe.clocked_rows ~step:"impure" spent m.Tir.tm_fns (fun n -> if Purity.StringSet.mem n r then Some [| true |] else Some [| false |]); r in
  let rec fix impure =
    let impure' = List.fold_left (fun acc (fd : Tir.fn_def) -> Reuse_probe.clocked spent fd.Tir.fn_name @@ fun () ->
        if Purity.StringSet.mem fd.Tir.fn_name acc then acc
        else if not (pure_with acc fd.Tir.fn_body) then Purity.StringSet.add fd.Tir.fn_name acc
        else acc) impure m.Tir.tm_fns in
    if Purity.StringSet.cardinal impure' = Purity.StringSet.cardinal impure then impure'
    else fix impure'
  in
  done_ (fix Purity.StringSet.empty)

let pure ctx e = pure_with ctx.impure e

(* Top-level names that are not shadowed by a local of the function being
   transformed.  A parameter named like a top-level function (say `items`)
   must still be captured. *)
let globals ctx = Defun.StringSet.filter (fun n -> not (SS.mem n ctx.locals)) ctx.top_level

(* [p]'s one use in [body] is a code-0 hole of the template [body] ends in,
   reached without a case (so the slot is rendered exactly once). *)
let rec slot_hole_ok (p : string) (body : Tir.expr) : bool =
  match body with
  | Tir.ELet (_, _, b) | Tir.ESeq (_, b) -> slot_hole_ok p b
  | Tir.EApp (f, args) when is_render f ->
    let rec go = function
      | Tir.ALit (March_ast.Ast.LitInt 0) :: Tir.AVar x :: _ when x.Tir.v_name = p -> true
      | _ :: _ :: rest -> go rest
      | _ -> false
    in
    go args
  | _ -> false

(* A path entry: a let (or an effect, for ESeq) on the way to the render,
   since the last case. *)
type entry = { e_var : string option; e_rhs : Tir.expr }

let hb_render_var (args : Tir.atom list) =
  mk_var "hb_render" (Tir.TFn (List.map atom_ty args, Tir.TUnit))

let rec seq = function
  | [] -> unit_e
  | [ s ] -> s
  | s :: rest -> Tir.ESeq (s, seq rest)

(* ── Concatenations spliced into holes ─────────────────────────────────

   A String hole whose value is a concatenation built on this path -- say
   [let href = "/products/" ++ int_to_string(id)] used only in
   [href="${href}"] -- is written piece by piece instead: the literals
   escaped now and copied as template text, an [int_to_string(n)] as the
   Int [n] (digits never need escaping), anything else as a String hole of
   the same context.  The concatenation, its String and the
   [int_to_string] Strings are never built.  Both are pure, so moving them
   to the hole changes nothing observable; each piece's variable must be
   bound once and used once, on this path (no case between).

   Escaping in HTML text and attribute context works byte by byte, so
   escaping the pieces is escaping their concatenation.  A whole-URL hole
   (href, src) also checks the URL's scheme, which looks at the start of
   the value; it is fused only when its first piece is a literal that
   settles the check -- a relative reference like "/products/" -- and its
   pieces are then escaped as attribute text, as an allowed URL is. *)

let html_escape_lit ~attr (s : string) : string =
  let b = Buffer.create (String.length s + 8) in
  String.iter (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '"' -> Buffer.add_string b "&quot;"
      | '\'' -> Buffer.add_string b "&#39;"
      | '`' when attr -> Buffer.add_string b "&#96;"
      | c -> Buffer.add_char b c) s;
  Buffer.contents b

(* Does the literal start of a URL settle url_scheme_is_allowed
   (march_ctx_escape.c) as allowed, whatever follows it?  True when, before
   any ':', it reaches a byte that ends a scheme (/ ? #) or one that can't
   be in one. *)
let url_prefix_allowed (s : string) : bool =
  let n = String.length s in
  let rec go i =
    if i >= n then false
    else
      let c = s.[i] in
      if Char.code c <= 0x20 || Char.code c = 0x7F then go (i + 1)
      else if c = ':' then false
      else if c = '/' || c = '?' || c = '#' then true
      else if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
              || (c >= '0' && c <= '9') || c = '+' || c = '-' || c = '.'
      then go (i + 1)
      else true
  in
  go 0

let is_concat (f : Tir.var) =
  match f.Tir.v_name with
  | "++" | "string_concat" | "string_concat3" | "string_concat_n" -> true
  | _ -> false

(* [e] is a chain of lets ending in a concatenation or [int_to_string]. *)
let rec tails_concat = function
  | Tir.ELet (_, _, b) -> tails_concat b
  | Tir.EApp (f, _) -> is_concat f || f.Tir.v_name = "int_to_string"
  | _ -> false

let fuse_holes ctx idx arr ps =
  let once n = Hashtbl.find_opt ctx.uses n = Some 1 && Hashtbl.find_opt ctx.binds n = Some 1 in
  let rhs_of n =
    if not (once n) then None
    else Option.map (fun i -> arr.(i).e_rhs) (Hashtbl.find_opt idx n) in
  (* The pieces of String atom [a], flattening nested concatenations, as
     (`Lit s | `Int atom | `Str atom), with the variables whose lets they
     replace. *)
  let rec pieces (a : Tir.atom) : ([ `Lit of string | `Int of Tir.atom | `Str of Tir.atom ] list * string list) =
    match a with
    | Tir.ALit (March_ast.Ast.LitString s) -> ([ `Lit s ], [])
    | Tir.AVar v when v.Tir.v_ty = Tir.TString ->
      (match rhs_of v.Tir.v_name with
       | Some (Tir.EApp (f, args)) when is_concat f
                                     && List.for_all (fun a -> atom_ty a = Tir.TString) args ->
         let parts = List.map pieces args in
         (List.concat_map fst parts, v.Tir.v_name :: List.concat_map snd parts)
       | Some (Tir.EApp (f, [ n ])) when f.Tir.v_name = "int_to_string" && atom_ty n = Tir.TInt ->
         ([ `Int n ], [ v.Tir.v_name ])
       | _ -> ([ `Str a ], []))
    | _ -> ([ `Str a ], [])
  in
  let lit s = (-1, Tir.ALit (March_ast.Ast.LitInt (-1)), Tir.ALit (March_ast.Ast.LitString s)) in
  let fused = ref SS.empty in
  let expand (code, c, v) =
    let whole = [ (code, c, v) ] in
    match v with
    | Tir.AVar x when x.Tir.v_ty = Tir.TString && (code = 0 || code = 1 || code = 3 || code = 6) ->
      (match rhs_of x.Tir.v_name with
       | Some (Tir.EApp (f, _)) when is_concat f ->
         let ps, names = pieces v in
         let code' =
           match code, ps with
           | 3, `Lit s :: _ when url_prefix_allowed s -> Some 1
           | 3, _ -> None
           | _ -> Some code in
         (match code' with
          | None -> whole
          | Some k ->
            fused := List.fold_left (fun s n -> SS.add n s) !fused names;
            let kc = Tir.ALit (March_ast.Ast.LitInt k) in
            List.map (function
                | `Lit s ->
                  lit (if k = 6 then s else html_escape_lit ~attr:(k = 1) s)
                | `Int n -> (k, kc, n)
                | `Str a -> (k, kc, a)) ps)
       | _ -> whole)
    | _ -> whole
  in
  let ps = List.concat_map expand ps in
  (* Adjacent literals become one. *)
  let rec merge = function
    | (-1, _, Tir.ALit (March_ast.Ast.LitString a)) :: (-1, _, Tir.ALit (March_ast.Ast.LitString b)) :: rest ->
      merge (lit (a ^ b) :: rest)
    | p :: rest -> p :: merge rest
    | [] -> []
  in
  ((if SS.is_empty !fused then ps else merge ps), !fused)

(* [e] in hb form: its output appended to [hb], value Unit.  Returns the
   expression and the hole variables it spliced (their lets are dropped by
   the caller). *)
let rec tr ctx (hb : Tir.var) (path : entry list) (e : Tir.expr) : Tir.expr * SS.t =
  match e with
  | Tir.ELet (r, rhs, body) when returns_after r body && tails_render ctx.cands rhs ->
    (* render, then the trailing work *)
    let rhs', moved = tr ctx hb path rhs in
    (Tir.ESeq (rhs', drop_final body), moved)
  | Tir.ELet (v, (Tir.ELet (y, a, b) as rhs), body)
    when Hashtbl.find_opt ctx.binds y.Tir.v_name = Some 1 && tails_concat rhs ->
    (* [let v = (let y = a in b) in body] is [let y = a in let v = b in
       body] when [y] is bound nowhere else (so it can't capture a name in
       [body]): the same evaluation order, with the concatenation [b] ends
       in now visible on the path for a hole to splice.  Only for that
       shape: partial calls and loops are matched with their lets. *)
    tr ctx hb path (Tir.ELet (y, a, Tir.ELet (v, b, body)))
  | Tir.ELet (v, rhs, body) ->
    let body', moved = tr ctx hb (path @ [ { e_var = Some v.Tir.v_name; e_rhs = rhs } ]) body in
    if SS.mem v.Tir.v_name moved then (body', SS.remove v.Tir.v_name moved)
    else (Tir.ELet (v, rhs, body'), moved)
  | Tir.ESeq (a, b) ->
    let b', moved = tr ctx hb (path @ [ { e_var = None; e_rhs = a } ]) b in
    (Tir.ESeq (a, b'), moved)
  | Tir.ECase (a, brs, d) ->
    let brs' = List.map (fun (br : Tir.branch) ->
        { br with Tir.br_body = fst (tr ctx hb [] br.Tir.br_body) }) brs in
    let d' = Option.map (fun e -> fst (tr ctx hb [] e)) d in
    (Tir.ECase (a, brs', d'), SS.empty)
  | Tir.EApp (f, args) when is_render f -> render_into ctx hb path args
  | Tir.EApp (g, args) when SS.mem g.Tir.v_name ctx.cands ->
    ctx.spliced := true;
    (match slot_call ctx hb path g args with
     | Some r -> r
     | None -> (call_hb hb g args, SS.empty))
  | Tir.EApp (p, _) when p.Tir.v_name = "panic" ->
    (Tir.ELet (mk_var (fresh "$panic") iolist_ty, e, unit_e), SS.empty)
  | _ -> failwith ("Html_dps: unexpected tail in " ^ ctx.owner)

and call_hb hb (g : Tir.var) args =
  let tys = Tir.TInt :: List.map atom_ty args in
  Tir.EApp (mk_var (hb_name g.Tir.v_name) (Tir.TFn (tys, Tir.TUnit)), Tir.AVar hb :: args)

and render_into ctx hb path args =
  let rec pairs = function
    | (Tir.ALit (March_ast.Ast.LitInt code) as c) :: v :: rest -> (code, c, v) :: pairs rest
    | [] -> []
    | _ -> failwith "Html_dps: html_render expects (code, value) pairs"
  in
  let ps = pairs args in
  (* Index the path by variable. *)
  let idx = Hashtbl.create 16 in
  List.iteri (fun i en -> match en.e_var with
      | Some n -> Hashtbl.replace idx n i | None -> ()) path;
  let arr = Array.of_list path in
  let ps, fused = fuse_holes ctx idx arr ps in
  if not (SS.is_empty fused) then ctx.spliced := true;
  let shape_of n =
    match Hashtbl.find_opt idx n with
    | None -> None
    | Some i ->
      if Hashtbl.find_opt ctx.uses n <> Some 1 || Hashtbl.find_opt ctx.binds n <> Some 1
      then None
      else
        let rhs = arr.(i).e_rhs in
        match direct_shape ctx.cands rhs with
        | Some (w, g, a) -> Some (i, Direct (w, g, a), pure ctx rhs)
        | None ->
          match loop_shape ctx.cands rhs with
          | Some (w, ld, xs) ->
            (* Pure when the chain (minus the lambda) and the lambda's body
               are: List.map itself only calls the lambda. *)
            let p = pure ctx (w unit_e) && pure ctx ld.Tir.fn_body in
            Some (i, Loop (w, ld, xs), p)
          | None ->
            if tails_render ctx.cands rhs then Some (i, Inline rhs, pure ctx rhs)
            else None
  in
  (* Candidate holes, in template order: (hole position, path index, shape, pure). *)
  let cands = List.filter_map (fun (pos, (code, _, v)) ->
      match v with
      | Tir.AVar x when code = 0 && is_iolist x.Tir.v_ty ->
        Option.map (fun (i, sh, p) -> (pos, i, sh, p)) (shape_of x.Tir.v_name)
      | _ -> None) (List.mapi (fun i p -> (i, p)) ps) in
  let pure_at i = pure ctx arr.(i).e_rhs in
  (* Drop candidates until no two effectful computations swap. *)
  let rec settle moved =
    let is_moved i = List.exists (fun (_, j, _, _) -> j = i) moved in
    let bad (pos, i, _, p) =
      (not p) &&
      ((* passes a later, unmoved, effectful let *)
        (let n = Array.length arr in
         let rec scan j = j < n && ((not (is_moved j) && not (pure_at j)) || scan (j + 1)) in
         scan (i + 1))
       ||
       (* swaps with another effectful moved computation *)
       List.exists (fun (pos', i', _, p') ->
           (not p') && ((i' > i && pos' < pos) || (i' < i && pos' > pos))) moved)
    in
    match List.find_opt bad moved with
    | None -> moved
    | Some b -> settle (List.filter (fun c -> c != b) moved)
  in
  let moved = settle cands in
  let moved_at = Hashtbl.create 8 in
  List.iter (fun (pos, i, sh, _) -> Hashtbl.replace moved_at pos (i, sh)) moved;
  let names = List.fold_left (fun s (_, i, _, _) ->
      match arr.(i).e_var with Some n -> SS.add n s | None -> s) SS.empty moved in
  (* Emit: runs of unmoved parts as hb_render, moved holes in place. *)
  let stmts = ref [] and run = ref [] in
  let flush () =
    if !run <> [] then begin
      let a = List.concat_map (fun (c, v) -> [ c; v ]) (List.rev !run) in
      stmts := Tir.EApp (hb_render_var (Tir.AVar hb :: a), Tir.AVar hb :: a) :: !stmts;
      run := []
    end
  in
  List.iteri (fun pos (code, c, v) ->
      let subst = match v with
        | Tir.AVar x when code = 0 -> List.assoc_opt x.Tir.v_name ctx.slot_subst
        | _ -> None in
      match subst with
      | Some stmt -> flush (); stmts := stmt :: !stmts
      | None ->
      match Hashtbl.find_opt moved_at pos with
      | None -> run := (c, v) :: !run
      | Some (_, sh) ->
        flush ();
        ctx.spliced := true;
        let s = match sh with
          | Direct (w, g, a) -> w (call_hb hb g a)
          | Loop (w, ld, xs) -> w (emit_loop ctx hb ld xs)
          | Inline rhs -> fst (tr ctx hb [] rhs)
        in
        stmts := s :: !stmts) ps;
  flush ();
  (seq (List.rev !stmts), SS.union names fused)

(* A call [g(..., body, ...)] in a tail, where [body] is an IOList built
   on this path (a template, or a direct/loop partial) and used once, and
   [g] is pure and puts that parameter in one hole: a layout and its slot.
   The body's computation -- with the partials its template splices -- is
   lifted into a slot function [owner$slotN(hb, fvs...)], and [g] is
   specialised to [g$hbslotN(hb, other args..., fvs...)], whose slot hole
   calls it.  The page then renders into one buffer through the layout.

   Order: the lifted computations now run inside [g], after [g]'s work
   before the hole and after the caller's later lets.  [g] is pure; an
   effectful lifted computation may only pass pure lets. *)
and slot_call ctx hb path (g : Tir.var) args : (Tir.expr * SS.t) option =
  match Hashtbl.find_opt ctx.by_name g.Tir.v_name with
  | None -> None
  | Some gd when Purity.StringSet.mem gd.Tir.fn_name ctx.impure -> None
  | Some gd when List.length gd.Tir.fn_params <> List.length args -> None
  | Some gd ->
    let arr = Array.of_list path in
    let idx = Hashtbl.create 16 in
    Array.iteri (fun i en -> match en.e_var with
        | Some n -> Hashtbl.replace idx n i | None -> ()) arr;
    let once n = Hashtbl.find_opt ctx.uses n = Some 1 && Hashtbl.find_opt ctx.binds n = Some 1 in
    let g_uses, _ = count_uses gd.Tir.fn_body in
    let spliceable rhs =
      direct_shape ctx.cands rhs <> None || loop_shape ctx.cands rhs <> None
      || tails_render ctx.cands rhs in
    let is_template rhs =
      match rhs with Tir.EApp (f, _) when is_render f -> true | _ -> spliceable rhs in
    let slot = List.find_map (fun (i, ((p : Tir.var), a)) ->
        match a with
        | Tir.AVar v when is_iolist p.Tir.v_ty && once v.Tir.v_name
                          && Hashtbl.find_opt g_uses p.Tir.v_name = Some 1
                          && slot_hole_ok p.Tir.v_name gd.Tir.fn_body ->
          (match Hashtbl.find_opt idx v.Tir.v_name with
           | Some k when is_template arr.(k).e_rhs -> Some (i, p, k)
           | _ -> None)
        | _ -> None)
        (List.mapi (fun i x -> (i, x)) (List.combine gd.Tir.fn_params args)) in
    match slot with
    | None -> None
    | Some (i, p, k) ->
      (* Lift the body and the holes of its template bound before it. *)
      let holes = match arr.(k).e_rhs with
        | Tir.EApp (f, a) when is_render f ->
          let rec go = function
            | Tir.ALit (March_ast.Ast.LitInt 0) :: Tir.AVar y :: rest -> y.Tir.v_name :: go rest
            | _ :: _ :: rest -> go rest
            | _ -> [] in
          go a
        | _ -> [] in
      let lifted = List.sort_uniq compare (k :: List.filter_map (fun y ->
          match Hashtbl.find_opt idx y with
          | Some j when j < k && once y && spliceable arr.(j).e_rhs -> Some j
          | _ -> None) holes) in
      let ok = List.for_all (fun l ->
          pure ctx arr.(l).e_rhs
          || (let n = Array.length arr in
              let rec scan j = j >= n
                               || ((List.mem j lifted || pure ctx arr.(j).e_rhs) && scan (j + 1)) in
              scan (l + 1))) lifted in
      if not ok then None
      else begin
        let var_of j = match arr.(j).e_var with
          | Some n -> n | None -> assert false in
        (* The slot body: the lifted lets in order, ending in the body. *)
        let rec build = function
          | [] -> assert false
          | [ j ] -> arr.(j).e_rhs
          | j :: rest ->
            let rhs = arr.(j).e_rhs in
            let ty = iolist_ty in
            Tir.ELet (mk_var (var_of j) ty, rhs, build rest)
        in
        let slot_body = build lifted in
        let fvs = Defun.free_vars_of_expr (globals ctx) slot_body []
                  |> List.filter (fun (v : Tir.var) -> SS.mem v.Tir.v_name ctx.locals) in
        let sname = fresh (ctx.owner ^ "$slot") in
        let shb = mk_var "$hb" Tir.TInt in
        let sbody, _ = tr ctx shb [] slot_body in
        let sparams = shb :: fvs in
        let svar = mk_var sname (Tir.TFn (List.map (fun (v : Tir.var) -> v.Tir.v_ty) sparams, Tir.TUnit)) in
        Provenance.record sname ~from:ctx.owner
          ~derived:(Provenance.Clone_of (ctx.owner, "hb-slot")) ~pass:"html-dps" ();
        ctx.extra := { Tir.fn_name = sname; fn_params = sparams; fn_ret_ty = Tir.TUnit;
                       fn_body = sbody; fn_kind = Tir.FnNormal } :: !(ctx.extra);
        (* g specialised: its slot hole calls the slot function. *)
        let gname = fresh (gd.Tir.fn_name ^ "$hbslot") in
        let ghb = mk_var "$hb" Tir.TInt in
        let fvs' = List.map (fun (v : Tir.var) -> mk_var (fresh "$sv") v.Tir.v_ty) fvs in
        let call_slot = Tir.EApp (svar, Tir.AVar ghb :: List.map (fun v -> Tir.AVar v) fvs') in
        let g_uses', g_binds' = count_uses gd.Tir.fn_body in
        let gctx = { ctx with uses = g_uses'; binds = g_binds'; locals = locals_of gd;
                              owner = gd.Tir.fn_name; spliced = ref false;
                              slot_subst = [ (p.Tir.v_name, call_slot) ] } in
        let gbody, _ = tr gctx ghb [] gd.Tir.fn_body in
        let others = List.filteri (fun j _ -> j <> i) gd.Tir.fn_params in
        let gparams = ghb :: others @ fvs' in
        let gvar = mk_var gname (Tir.TFn (List.map (fun (v : Tir.var) -> v.Tir.v_ty) gparams, Tir.TUnit)) in
        Provenance.record gname ~from:gd.Tir.fn_name
          ~derived:(Provenance.Clone_of (gd.Tir.fn_name, "hb-slot")) ~pass:"html-dps" ();
        ctx.extra := { Tir.fn_name = gname; fn_params = gparams; fn_ret_ty = Tir.TUnit;
                       fn_body = gbody; fn_kind = Tir.FnNormal } :: !(ctx.extra);
        let oargs = List.filteri (fun j _ -> j <> i) args in
        let call = Tir.EApp (gvar, Tir.AVar hb :: oargs @ List.map (fun v -> Tir.AVar v) fvs) in
        Some (call, List.fold_left (fun s j -> SS.add (var_of j) s) SS.empty lifted)
      end

(* A loop appending [ld]'s body for each element of [xs]:
     fn owner$hbN(hb, fvs..., xs) =
       case xs of Cons(h, t) -> (let p = h in <body>); owner$hbN(hb, fvs..., t)
                | _ -> () *)
and emit_loop ctx hb (ld : Tir.fn_def) (xs : Tir.atom) : Tir.expr =
  let name = fresh (ctx.owner ^ "$each") in
  let fvs = Defun.free_vars_of_expr (globals ctx) ld.Tir.fn_body ld.Tir.fn_params
            |> List.filter (fun (v : Tir.var) -> SS.mem v.Tir.v_name ctx.locals) in
  let xs_ty = atom_ty xs in
  let elt_ty = match xs_ty with Tir.TCon ("List", [ t ]) -> t | _ -> Tir.TUnit in
  let hb' = mk_var "$hb" Tir.TInt in
  let xs' = mk_var (fresh "$xs") xs_ty in
  let h = mk_var (fresh "$h") elt_ty and t = mk_var (fresh "$t") xs_ty in
  let params = hb' :: fvs @ [ xs' ] in
  let self = mk_var name (Tir.TFn (List.map (fun (v : Tir.var) -> v.Tir.v_ty) params, Tir.TUnit)) in
  let p = List.hd ld.Tir.fn_params in
  let body_hb, _ = tr ctx hb' [] ld.Tir.fn_body in
  let step =
    Tir.ESeq (Tir.ELet (p, Tir.EAtom (Tir.AVar h), body_hb),
              Tir.EApp (self, Tir.AVar hb' :: List.map (fun v -> Tir.AVar v) fvs @ [ Tir.AVar t ])) in
  let body =
    Tir.ECase (Tir.AVar xs',
               [ { Tir.br_tag = "Cons"; br_vars = [ h; t ]; br_body = step } ],
               Some unit_e) in
  Provenance.record name ~from:ctx.owner
    ~derived:(Provenance.Clone_of (ctx.owner, "hb-loop")) ~pass:"html-dps" ();
  ctx.extra := { Tir.fn_name = name; fn_params = params; fn_ret_ty = Tir.TUnit;
                 fn_body = body; fn_kind = Tir.FnNormal } :: !(ctx.extra);
  Tir.EApp (self, Tir.AVar hb :: List.map (fun v -> Tir.AVar v) fvs @ [ xs ])

let rec has_letrec = function
  | Tir.ELetRec _ -> true
  | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> has_letrec a || has_letrec b
  | Tir.ECase (_, brs, d) ->
    List.exists (fun (br : Tir.branch) -> has_letrec br.Tir.br_body) brs
    || (match d with Some e -> has_letrec e | None -> false)
  | _ -> false

(* ── Module driver ─────────────────────────────────────────────────────── *)

let run (m : Tir.tir_module) : Tir.tir_module =
  if not !Lower_state.html_render_native then m
  else
    let cands = candidates m in
    if SS.is_empty cands then m
    else
      let impure = impure_fns m in
      let by_name = Hashtbl.create 64 in
      List.iter (fun (fd : Tir.fn_def) -> Hashtbl.replace by_name fd.Tir.fn_name fd) m.Tir.tm_fns;
      let top_level = List.fold_left (fun s (fd : Tir.fn_def) ->
          Defun.StringSet.add fd.Tir.fn_name s) Defun.StringSet.empty m.Tir.tm_fns in
      let extra = ref [] in
      let fns = List.concat_map (fun (fd : Tir.fn_def) ->
          if not (SS.mem fd.Tir.fn_name cands) then [ fd ]
          else Reuse_probe.work ~step:"splice" ~own:(fun () -> [ Reuse_probe.F fd ])
              ~facts:(fun () -> Reuse_probe.per_name fd (fun n ->
                  (if SS.mem n cands then [ Reuse_probe.S "c" ] else [])
                  @ (if Purity.StringSet.mem n impure then [ Reuse_probe.S "i" ] else [])
                  @ (if SS.mem n cands then [ Reuse_probe.F (Hashtbl.find by_name n) ] else [])))
              ~out:(List.map (fun f -> Reuse_probe.F f)) fd.Tir.fn_name @@ fun () -> begin
            let uses, binds = count_uses fd.Tir.fn_body in
            let ctx = { cands; impure; top_level; uses; binds; locals = locals_of fd;
                        owner = fd.Tir.fn_name; extra; spliced = ref false;
                        by_name; slot_subst = [] } in
            let hb = mk_var "$hb" Tir.TInt in
            let body, _ = tr ctx hb [] fd.Tir.fn_body in
            let name = hb_name fd.Tir.fn_name in
            Provenance.record name ~from:fd.Tir.fn_name
              ~derived:(Provenance.Clone_of (fd.Tir.fn_name, "hb")) ~pass:"html-dps" ();
            let variant = { Tir.fn_name = name; fn_params = hb :: fd.Tir.fn_params;
                            fn_ret_ty = Tir.TUnit; fn_body = body; fn_kind = Tir.FnNormal } in
            if not !(ctx.spliced) then
              (* Nothing spliced: [fd] keeps its body.  A lambda in it must
                 not be duplicated into the variant (Defun would lift two
                 functions of one name), so then the variant appends [fd]'s
                 result instead. *)
              if not (has_letrec fd.Tir.fn_body) then [ fd; variant ]
              else
                let r = mk_var (fresh "$r") iolist_ty in
                let pargs = List.map (fun v -> Tir.AVar v) fd.Tir.fn_params in
                let fty = Tir.TFn (List.map (fun (v : Tir.var) -> v.Tir.v_ty) fd.Tir.fn_params,
                                   iolist_ty) in
                let a = [ Tir.ALit (March_ast.Ast.LitInt 0); Tir.AVar r ] in
                let body = Tir.ELet (r, Tir.EApp (mk_var fd.Tir.fn_name fty, pargs),
                                     Tir.EApp (hb_render_var (Tir.AVar hb :: a), Tir.AVar hb :: a)) in
                [ fd; { variant with Tir.fn_body = body } ]
            else
              let h = mk_var "$hb" Tir.TInt in
              let pargs = List.map (fun v -> Tir.AVar v) fd.Tir.fn_params in
              let vty = Tir.TFn (Tir.TInt :: List.map (fun (v : Tir.var) -> v.Tir.v_ty) fd.Tir.fn_params,
                                 Tir.TUnit) in
              let wrapper =
                Tir.ELet (h, Tir.EApp (mk_var "hb_new" (Tir.TFn ([], Tir.TInt)), []),
                          Tir.ESeq (Tir.EApp (mk_var name vty, Tir.AVar h :: pargs),
                                    Tir.EApp (mk_var "hb_finish" (Tir.TFn ([ Tir.TInt ], iolist_ty)),
                                              [ Tir.AVar h ]))) in
              [ { fd with Tir.fn_body = wrapper }; variant ]
          end) m.Tir.tm_fns in
      { m with Tir.tm_fns = fns @ List.rev !extra }
