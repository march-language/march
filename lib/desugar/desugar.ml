(** March desugaring pass.

    Transforms the surface AST into a simpler "core" form that the type
    checker and all subsequent passes can handle uniformly.  The key
    transformations are:

    1. **Multi-head function desugaring** — consecutive fn clauses with the
       same name are already grouped into a single [DFn] by the parser's
       [group_fn_clauses].  Here we turn a [fn_def] with more than one
       clause (or with pattern params in a single clause) into a single
       clause whose body is a [match] expression.

       Before:
         fn fib(0) do 1 end
         fn fib(1) do 1 end
         fn fib(n) do fib(n-1) + fib(n-2) end

       After grouping (done by parser):
         DFn { fn_clauses = [clause0; clause1; clause2] }

       After desugaring (done here):
         DFn { fn_clauses = [
           { fc_params  = [FPNamed "__arg0"]
           ; fc_guard   = None
           ; fc_body    = EMatch(__arg0, [
               0   -> 1
               1   -> 1
               n   -> fib(n-1) + fib(n-2)
             ])
           }
         ]}

    2. **Pipe desugaring** — [x |> f] becomes [f(x)].

    3. **If without else** (future) — for now [if] always requires else.

    The output is still an [Ast.module_] — we don't introduce a separate
    Core AST yet.  That will come when we have enough typed information to
    make it worthwhile. *)

open March_ast.Ast
module Err = March_errors.Errors

(* ---- Utilities ---- *)

(** Counter for generating unique synthetic spans for synthesised params.
    Each call to [fresh_arg_name] gets a distinct [start_line] so that
    the typechecker can annotate each synthesised [__argN] param at its
    own slot in the type_map, avoiding collisions across functions that
    previously all shared [dummy_span] and got the wrong inferred type. *)
let _synth_counter = ref 0

(** Generate fresh argument names __arg0, __arg1 … for synthesised match
    scrutinees.  These are prefixed with "__" to avoid shadowing user
    bindings.  Each generated name gets a unique synthetic span so the
    typechecker's type_map entries don't collide across functions. *)
let fresh_arg_name i =
  incr _synth_counter;
  let txt = Printf.sprintf "__arg%d" i in
  { txt; span = { file = "__synth__";
                  start_line = !_synth_counter;
                  start_col  = i;
                  end_line   = 0;
                  end_col    = 0 } }

(** True if a fn_param is "trivially named" — i.e. it is an [FPNamed]
    with no need to match.  A single clause of all trivially-named params
    needs no match desugaring. *)
let is_trivial_param = function
  | FPNamed _ -> true
  | FPPat (PatVar _) -> true   (* single var pattern is just a binding *)
  | FPPat _ -> false
  | FPDefault _ -> false  (* forces desugar to run expand_defaults_in_def *)

(** A guard looks like a type-class constraint (e.g. [Eq(a)]) when it is a
    constructor application whose constructor name starts with an uppercase
    letter.  Such guards should be preserved in [fc_guard] rather than
    pushed into a match-branch guard so that the type checker can recognize
    and handle them as interface constraints on the function's scheme. *)
let is_class_constraint_guard = function
  | Some (ECon (name, _, _))
    when String.length name.txt > 0
      && Char.uppercase_ascii name.txt.[0] = name.txt.[0] -> true
  | _ -> false

(** True if a single-clause fn needs no match desugaring at all. *)
let clause_is_trivial (clause : fn_clause) =
  (clause.fc_guard = None || is_class_constraint_guard clause.fc_guard)
  && List.for_all is_trivial_param clause.fc_params

(** Convert an [fn_param] into the [pattern] used as a branch arm.
    - [FPNamed p]        → PatVar p.param_name
    - [FPPat p]          → p  (already a pattern) *)
let fn_param_to_pattern : fn_param -> pattern = function
  | FPNamed p -> PatVar p.param_name
  | FPPat  p  -> p
  | FPDefault (p, _) -> PatVar p.param_name

(** Convert an [fn_param] into the "declaration" form used in the
    single merged clause.  We always use an [FPNamed] with the generated
    arg name so the type checker sees a simple named param. *)
let mk_named_param name : fn_param =
  FPNamed { param_name = name; param_ty = None; param_lin = Unrestricted }

(* ---- HTML IOList generation for ~H sigil ---- *)

(** Decompose an interpolation into a flat list of parts.

    The parser emits interpolations as a single shape (see [desugar_interp] in
    [lib/parser/parser.mly]):
      "prefix" ++ to_string(e1) ++ "mid" ++ to_string(e2) ++ "suffix"
    (the callee spelled [Ast.interp_to_string], "$to_string", so a hole is
    never confused with a `to_string(...)` the program wrote) and this pass then collapses `++` chains of 3+ into [string_concat3], so
    both shapes reach here — the concat3 one because [ESigil]'s arm calls
    [desugar_expr] on its content before handing it over.

    Keeping this in sync with those two shapes is load-bearing:
    [html_interp_to_iolist] identifies the dynamic parts by matching
    [to_string(e)] *per part*, so a shape this function cannot see through
    collapses the whole template into ONE opaque part — silently disabling HTML
    auto-escaping (and island/CSRF rewriting) rather than failing. That has
    happened twice, and it fails OPEN: the template still renders, unsafely.
    Guarded by the `~H sigil codegen` tests. *)
let rec decompose_concat (e : expr) : expr list =
  match e with
  | EApp (EVar { txt = "++"; _ }, [left; right], _sp) ->
    decompose_concat left @ decompose_concat right
  | EApp (EVar { txt = "string_concat3"; _ }, [a; b; c], _sp) ->
    decompose_concat a @ decompose_concat b @ decompose_concat c
  | EApp (EVar { txt = "string_concat_n"; _ }, parts, _sp) ->
    List.concat_map decompose_concat parts
  | _ -> [e]

(** Number of operands in a [++] chain, without building the list. *)
let concat_chain_len (e : expr) : int = List.length (decompose_concat e)

(** Rebuild a flattened [++] chain as a single concat.

    Three shapes, by operand count, and the boundary is not a tuning knob:

    - 1 operand is itself; 2 is [++]; 3 is [string_concat3].  Each of those is
      already ONE allocation and ONE copy of each byte, which is the best any
      concat can do — there is nothing for an n-ary form to improve.
    - 4 or more becomes [string_concat_n], which sums every part's length once,
      allocates once, and copies each byte once.

    Why not keep folding [string_concat3]?  Because that fold re-copies the
    accumulated prefix at every link, so k parts cost O(k^2) bytes copied.  With
    short operands that is invisible and the fold was measured faster than the
    cons-list [string_join] it replaced; with 4KB operands it is the difference
    between 0.03s and 0.5s at k=32 (see
    specs/progress/2026-07-27-large-operand-interpolation-is-quadratic-again-needs-string.md).
    A count-based choice BETWEEN those two strategies could not work, because
    the parser knows operand count but not operand size.  This is not that
    choice: [string_concat_n] is linear at every size, so the only thing the
    count decides is whether an n-ary call would beat a shape that is already
    optimal, and below 4 it does not.

    Evaluation order is left-to-right in all three shapes, matching [++]'s own
    associativity, so the result string is unchanged. *)
let fold_concat3 (parts : expr list) (sp : span) : expr =
  let cat2 a b = EApp (EVar { txt = "++"; span = sp }, [a; b], sp) in
  match parts with
  | []            -> ELit (LitString "", sp)
  | [x]           -> x
  | [x; y]        -> cat2 x y
  | [x; y; z]     -> EApp (EVar { txt = "string_concat3"; span = sp }, [x; y; z], sp)
  | _             -> EApp (EVar { txt = "string_concat_n"; span = sp }, parts, sp)

(* ── CSRF token injection in ~H ──────────────────────────────────────────── *)

(* B16 note: ~H used to auto-inject a `CSRF.tag_string(conn)` call after
   every mutating `<form method="post|put|patch|delete">` opening tag,
   UNCONDITIONALLY assuming a free `conn` variable in scope (the Bastion
   convention). That broke every non-Bastion ~H user with a baffling
   unbound-`conn` error, so the injection was removed entirely — which in
   turn silently dropped CSRF protection from every Bastion app (every POST
   started 403ing). The resolution keeps both behaviours: injection now
   fires ONLY when a `conn` binding is lexically in scope at the ~H sigil
   (function/lambda parameter, `let`/`let?` binding earlier in the block, or
   a match-branch pattern). Templates without `conn` render verbatim and
   never see an unbound-`conn` error; templates following the Bastion
   convention keep automatic CSRF protection.

   A token the author interpolates in the form as well (`${CSRF.tag(conn)}`,
   `${CSRF.tag_string(conn)}`) replaces the injected one, with a
   [redundant_csrf_token] warning, so the form has exactly one either way.
   `tag_string` returns a String, which the contextual escaper would render as
   visible `&lt;input ...` text, leaving the form with no token. So in such a
   form its hole becomes the same unescaped fragment the injected call is.

   The opening tag may contain holes. The scan therefore reads the whole
   template (see [scan_csrf_forms]), never one literal at a time: a hole splits
   `<form method="post" action="/reset/${t}">` into two literals, neither of
   which holds the whole tag, and looking for the tag inside one literal left
   such forms silently unprotected until 2026-12-28. *)

(** Is a `conn` binding lexically in scope at the expression currently being
    desugared?  Maintained imperatively (like [expr_err_ctx]) because
    [desugar_expr] doesn't thread an environment.  Scope owners save/restore
    via [with_conn_scope]. *)
let csrf_conn_in_scope : bool ref = ref false

(** Run [f] with [csrf_conn_in_scope] additionally enabled when [flag] holds,
    restoring the previous value afterwards (exception-safe). *)
let with_conn_scope (flag : bool) (f : unit -> 'a) : 'a =
  let saved = !csrf_conn_in_scope in
  csrf_conn_in_scope := saved || flag;
  Fun.protect ~finally:(fun () -> csrf_conn_in_scope := saved) f

(** Does pattern [p] bind a variable named [conn]? *)
let rec pat_binds_conn (p : pattern) : bool =
  match p with
  | PatWild _ | PatLit _ -> false
  | PatVar n -> n.txt = "conn"
  | PatCon (_, ps) -> List.exists pat_binds_conn ps
  | PatAtom (_, ps, _) -> List.exists pat_binds_conn ps
  | PatTuple (ps, _) -> List.exists pat_binds_conn ps
  | PatRecord (fields, _) -> List.exists (fun (_, fp) -> pat_binds_conn fp) fields
  | PatAs (inner, n, _) -> n.txt = "conn" || pat_binds_conn inner
  | PatOr (ps, _) -> List.exists pat_binds_conn ps

(** Does a function parameter bind [conn]? *)
let fn_param_binds_conn : fn_param -> bool = function
  | FPNamed p | FPDefault (p, _) -> p.param_name.txt = "conn"
  | FPPat pat -> pat_binds_conn pat

let params_bind_conn (ps : fn_param list) : bool =
  List.exists fn_param_binds_conn ps

let lam_params_bind_conn (ps : param list) : bool =
  List.exists (fun (p : param) -> p.param_name.txt = "conn") ps

(* What a <form>'s opening tag says about its method. *)
type csrf_method =
  | Csrf_mutating   (* post, put, patch or delete *)
  | Csrf_safe       (* anything else, or no method: a browser sends GET *)
  | Csrf_unknown    (* the method's value contains a hole *)

type csrf_form = {
  cf_method : csrf_method;
  cf_close : int;  (* offset just after the opening tag's [>] *)
  cf_end : int;    (* offset where the form's contents end *)
}

(* Stands for one non-literal part in the text [scan_csrf_forms] reads. *)
let csrf_hole_char = '\000'

(** Every [<form>] opening tag in [src], in order.

    [src] is the WHOLE template: its literal parts with one [csrf_hole_char]
    in place of each hole, so a tag reads as one piece however many holes it
    has. A `>` inside a hole's expression is not in [src] at all.

    Attributes are read the way the HTML standard's tokenizer reads them: a
    `>` inside a quoted value does not end the tag, names are case-insensitive,
    spaces may surround the `=`, and the first [method] wins.

    A `<form` is looked for everywhere, comments and scripts included, because
    each error is on the loud side: a token injected where markup cannot go is
    a [template_fragment_position] error, and a form missed is silent. The
    scan resumes right after each `<form`, so an odd one (an open quote in a
    script's string) cannot hide a later one.

    A form's contents end at the next `</form` or `<form`. *)
let scan_csrf_forms (src : string) : csrf_form list =
  let low = String.lowercase_ascii src in
  let len = String.length low in
  let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' || c = '\012' in
  (* [tag] at [i], followed by something that ends a tag name, so that
     "<formdata" and "<format" are not forms. *)
  let tag_at tag i =
    let e = i + String.length tag in
    e <= len && String.sub low i (String.length tag) = tag
    && (e = len || is_ws low.[e] || low.[e] = '>' || low.[e] = '/') in
  let rec skip_while f i = if i < len && f low.[i] then skip_while f (i + 1) else i in
  let classify v =
    if String.contains v csrf_hole_char then Csrf_unknown
    else if List.mem v ["post"; "put"; "patch"; "delete"] then Csrf_mutating
    else Csrf_safe in
  (* Reads attributes from [i]: the method and the offset after the closing
     `>`, or [None] when the template ends inside the tag. *)
  let rec attrs meth i =
    let i = skip_while (fun c -> is_ws c || c = '/') i in
    if i >= len then None
    else if low.[i] = '>' then Some (Option.value meth ~default:Csrf_safe, i + 1)
    else begin
      let name_end =
        skip_while (fun c -> not (is_ws c || c = '/' || c = '>' || c = '=')) (i + 1) in
      let name = String.sub low i (name_end - i) in
      let eq = skip_while is_ws name_end in
      if eq >= len || low.[eq] <> '=' then attrs meth name_end
      else begin
        let v = skip_while is_ws (eq + 1) in
        let start, stop, next =
          if v < len && (low.[v] = '"' || low.[v] = '\'') then
            let e = skip_while (fun c -> c <> low.[v]) (v + 1) in
            (v + 1, e, e + 1)
          else
            (* `/>` ends an unquoted value, as in the escaper's table
               (specs/security/html-contexts.tbl). *)
            let rec go j =
              if j >= len || is_ws low.[j] || low.[j] = '>'
                 || (low.[j] = '/' && j + 1 < len && low.[j + 1] = '>')
              then j else go (j + 1) in
            let e = go v in
            (v, e, e) in
        let meth =
          if name = "method" && meth = None
          then Some (classify (String.sub low start (stop - start))) else meth in
        attrs meth next
      end
    end
  in
  let rec contents_end i =
    if i >= len then len
    else if low.[i] = '<' && (tag_at "</form" i || tag_at "<form" i) then i
    else contents_end (i + 1) in
  let rec scan acc i =
    match String.index_from_opt low i '<' with
    | None -> List.rev acc
    | Some i when tag_at "<form" i ->
      let acc = match attrs None (i + 5) with
        | Some (cf_method, cf_close) ->
          { cf_method; cf_close; cf_end = contents_end cf_close } :: acc
        | None -> acc in
      scan acc (i + 5)
    | Some i -> scan acc (i + 1)
  in
  scan [] 0

(** Diagnostic sink for expression-level desugar errors.

    [desugar_expr] is public API called without an error context by the
    REPL and other tools, so [desugar_module ~errors] communicates its
    context via this ref for the duration of the module pass.  When a
    caller-supplied context is installed, errors are reported through the
    standard [Errors] diagnostic machinery (positioned span, rendered by
    the drivers that check [has_errors]).  When no context was supplied,
    we raise the same positioned [ParseError] exception the parse path
    uses — loud failure, never silently-wrong desugared code. *)
let expr_err_ctx : Err.ctx option ref = ref None

let desugar_expr_error ~code ~(sp : span) ?hint msg : unit =
  match !expr_err_ctx with
  | Some ctx ->
    Err.report ctx
      { severity = Err.Error; span = sp; message = msg; labels = [];
        notes = (match hint with Some h -> [h] | None -> []);
        code; fix = None }
  | None ->
    let pos = { Lexing.pos_fname = sp.file;
                pos_lnum = sp.start_line;
                pos_bol  = 0;
                pos_cnum = sp.start_col } in
    raise (March_errors.Errors.ParseError (msg, hint, pos))

(* Same sink, Warning severity. Unlike the error path this does NOT raise when
   no context is installed: a warning that aborts the REPL would be worse than
   the thing it warns about. *)
let desugar_expr_warning ~code ~(sp : span) ?hint msg : unit =
  match !expr_err_ctx with
  | Some ctx ->
    Err.report ctx
      { severity = Err.Warning; span = sp; message = msg; labels = [];
        notes = (match hint with Some h -> [h] | None -> []);
        code; fix = None }
  | None -> ()

(* Is [n] the function [f], bare or behind a module path? *)
let is_csrf_fn f n = n = f || String.ends_with ~suffix:("." ^ f) n

(* Is this part an explicit CSRF token hole, `${CSRF.tag(conn)}` or
   `${CSRF.tag_string(conn)}`? Then [Some (call, returns_string)]. At this
   point in the pipeline a hole is still `$to_string(inner)`; the contextual
   escaper is applied later.

   Matched EXACTLY (or as a dotted suffix of a module path), never as a loose
   substring. The asymmetry matters: a false negative leaves a duplicate token,
   which is ugly. A FALSE POSITIVE suppresses injection and leaves the form
   unprotected. So this errs towards not matching. *)
let explicit_csrf_token (e : expr) : (expr * bool) option =
  match e with
  | EApp (EVar { txt = "$to_string"; _ },
          [EApp (EVar { txt = n; _ }, _, _) as call], _) ->
    if is_csrf_fn "CSRF.tag" n then Some (call, false)
    else if is_csrf_fn "CSRF.tag_string" n then Some (call, true)
    else None
  | _ -> None

(* The parse context at the start of each part of a template, for the parts
   the context walk reaches (it stops at the first position it rejects, which
   is a compile error anyway). *)
let part_contexts (parts : expr list) : March_ctxesc.Context.t list =
  let module A = March_ctxesc.Automaton in
  let tbl = Lazy.force A.default in
  let rec go ctx acc = function
    | [] -> List.rev acc
    | part :: rest ->
      let acc = ctx :: acc in
      let next = match part with
        | ELit (LitString s, _) ->
          (match A.consume_literal tbl ctx s with
           | Ok o -> Some o.A.ctx | Error _ -> None)
        | EApp (EVar { txt = "$to_string"; _ }, _, _) ->
          (match A.consume_interp tbl ctx with
           | Ok (_, _, c) -> Some c | Error _ -> None)
        | _ -> Some ctx in
      (match next with Some c -> go c acc rest | None -> List.rev acc)
  in
  go March_ctxesc.Context.initial [] parts

(** Put a [CSRF.tag_string(conn)] call right after the opening tag of each
    mutating [<form>] in a ~H parts list, splitting the literal there. The
    call returns [String]; [html_interp_to_iolist] wraps it as a leaf.

    Each form is judged on its own. A template-wide check would be harmful: of
    two forms, one with an explicit token, BOTH would lose injection.

    - Method known to mutate: one token. An explicit one in the form's contents
      is used instead of an injected one, with a warning that it is redundant.
    - Method contains a hole: a token too, with a warning. The two mistakes are
      not equal: a missing token leaves a form that posts unprotected, an extra
      one puts the token in the URL of a form that turns out to be GET. The
      warning is there because the second is a leak. An explicit token settles
      the question, so then there is neither injection nor warning.
    - Any other method: nothing.

    Only called when [csrf_conn_in_scope] holds. *)
let inject_csrf_tokens (parts : expr list) (sp : span) : expr list =
  let v s = EVar { txt = s; span = sp } in
  let csrf_call = EApp (v "CSRF.tag_string", [v "conn"], sp) in
  let buf = Buffer.create 256 in
  let placed = List.map (fun part ->
      let ofs = Buffer.length buf in
      (match part with
       | ELit (LitString s, _) -> Buffer.add_string buf s
       | _ -> Buffer.add_char buf csrf_hole_char);
      (ofs, part)) parts in
  let forms = List.filter (fun f -> f.cf_method <> Csrf_safe)
      (scan_csrf_forms (Buffer.contents buf)) in
  if forms = [] then parts
  else begin
    (* An author's token counts for a form only when both are in element
       content, or both in a raw-text element's body: a script that builds a
       form puts the token in its string. A token in an attribute value, or in
       a script inside a real form, gives that form no hidden input. *)
    let contexts = Array.of_list (part_contexts parts) in
    let state_at at =
      List.find_mapi (fun i (ofs, part) ->
          if i >= Array.length contexts then None
          else match part with
            | ELit (LitString s, _) when at > ofs && at <= ofs + String.length s ->
              (match March_ctxesc.Automaton.consume_literal
                       (Lazy.force March_ctxesc.Automaton.default) contexts.(i)
                       (String.sub s 0 (at - ofs)) with
               | Ok o -> Some o.March_ctxesc.Automaton.ctx.March_ctxesc.Context.state
               | Error _ -> None)
            | ELit _ -> None
            | _ when at = ofs -> Some contexts.(i).March_ctxesc.Context.state
            | _ -> None) placed in
    let markup = Some March_ctxesc.Context.Pcdata
    and raw_text = Some March_ctxesc.Context.Rcdata in
    let tokens = List.filter_map (fun (ofs, part) ->
        Option.map (fun (call, is_string) -> (ofs, call, is_string))
          (explicit_csrf_token part)) placed in
    (* The author's tokens in form [f], and whether they are in markup. *)
    let explicit_in f =
      let st = state_at f.cf_close in
      if st <> markup && st <> raw_text then ([], false)
      else
        (List.filter (fun (ofs, _, _) ->
             ofs >= f.cf_close && ofs < f.cf_end && state_at ofs = st) tokens,
         st = markup) in
    let inject_at =
      List.filter_map (fun f ->
          match f.cf_method, explicit_in f with
          | Csrf_mutating, (_ :: _, true) ->
            desugar_expr_warning ~code:Err.Code.redundant_csrf_token ~sp
              ~hint:("Remove the explicit token — ~H injects one automatically \
                      for a mutating <form> whenever `conn` is in scope.")
              "This <form> already interpolates a CSRF token, so ~H did not \
               inject one. Emitting both would put two hidden _csrf_token \
               inputs in the form.";
            None
          (* In a script's string the author's token is the only one there can
             be, so it is not redundant. *)
          | (Csrf_mutating | Csrf_unknown), (_ :: _, _) -> None
          | Csrf_unknown, ([], _) ->
            desugar_expr_warning ~code:Err.Code.csrf_method_unknown ~sp
              ~hint:("Write one <form> per method, each with a literal \
                      `method`. If this form never uses GET, \
                      interpolate `CSRF.tag(conn)` in it to say so.")
              "This <form>'s method is an interpolated value, so ~H cannot \
               tell whether the form needs a CSRF token. It injected one. If \
               the method is GET at run time, the browser puts the token in \
               the URL, where logs and other sites can see it.";
            Some f.cf_close
          | _, ([], _) -> Some f.cf_close
          | Csrf_safe, _ -> None) forms in
    let raw_strings =
      List.concat_map (fun f ->
          match explicit_in f with
          | own, true ->
            List.filter_map (fun (ofs, call, is_string) ->
                if is_string then Some (ofs, call) else None) own
          | _, false -> []) forms in
    List.concat_map (fun (ofs, part) ->
        match part with
        | ELit (LitString s, lsp) ->
          let stop = ofs + String.length s in
          let lit a b = ELit (LitString (String.sub s (a - ofs) (b - a)), lsp) in
          (* An opening tag's `>` is always literal text, so each offset falls
             in exactly one literal, after at least one of its bytes. *)
          let rec cut from = function
            | [] -> [lit from stop]
            | at :: rest -> lit from at :: csrf_call :: cut at rest in
          cut ofs (List.filter (fun at -> at > ofs && at <= stop) inject_at)
        | _ ->
          (match List.assoc_opt ofs raw_strings with
           | Some call -> [call]
           | None -> [part])) placed
  end

(* ── Island tags in ~H ─────────────────────────────────────────────────── *)

(** The attributes of the opening tag whose name ends at [i] in [text], as
    [(name, value_start, value_stop)] in order (an attribute without a value is
    left out), with the offset just after the tag's [>] and whether it ends in
    [/>].  [None] when the text ends inside the tag.

    Read the way the HTML standard's tokenizer does: a [>] inside a quoted value
    does not end the tag, and spaces may surround the [=].  An unquoted value
    ends at [/>], as in the escaper's table (specs/security/html-contexts.tbl). *)
let html_tag_attrs (text : string) (i : int)
    : ((string * int * int) list * int * bool) option =
  let len = String.length text in
  let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' || c = '\012' in
  let rec skip f i = if i < len && f text.[i] then skip f (i + 1) else i in
  let closes j = j + 1 < len && text.[j] = '/' && text.[j + 1] = '>' in
  let rec go acc i =
    let i = skip is_ws i in
    if i >= len then None
    else if text.[i] = '>' then Some (List.rev acc, i + 1, false)
    else if closes i then Some (List.rev acc, i + 2, true)
    else if text.[i] = '/' then go acc (i + 1)
    else begin
      let name_end =
        skip (fun c -> not (is_ws c || c = '/' || c = '>' || c = '=')) (i + 1) in
      let name = String.lowercase_ascii (String.sub text i (name_end - i)) in
      let eq = skip is_ws name_end in
      if eq >= len || text.[eq] <> '=' then go acc name_end
      else begin
        let v = skip is_ws (eq + 1) in
        if v < len && (text.[v] = '"' || text.[v] = '\'') then
          let stop = skip (fun c -> c <> text.[v]) (v + 1) in
          go ((name, v + 1, stop) :: acc) (stop + 1)
        else begin
          let rec unquoted j =
            if j >= len || is_ws text.[j] || text.[j] = '>' || closes j
            then j else unquoted (j + 1) in
          let stop = unquoted v in
          go ((name, v, stop) :: acc) stop
        end
      end
    end
  in
  go [] i

(** Replace each [<island>] tag in an ~H sigil's parts with a call that renders
    the component:

      <island name='Counter' />                 -- no props
      <island name='Counter' props=${expr} />   -- with props

    become

      IslandView.island("Counter", "{}")
      IslandView.island_ssr("Counter", Json.to_string(to_json(Counter.create(expr))),
                            IOList.to_string(Counter.render(Counter.create(expr))))

    A hole splits a tag across several literals, and one literal can hold a tag
    and other markup, so the scan reads the whole template: its literals with
    one placeholder byte for each hole.  Only the tag itself is replaced, with
    an [</island>] that follows it directly.  (Until 2026-12-28 this looked at
    the START of one literal at a time and replaced the whole literal: markup
    after a tag was dropped, and a tag after other markup was sent as is.)

    A tag inside a comment, a script or an attribute value is text there, and
    stays; the context automaton says which those are.  A tag this cannot turn
    into a call, or a value in it that has no effect, is reported. *)
let process_island_tags (parts : expr list) (sp : span) : expr list =
  let module A = March_ctxesc.Automaton in
  let tag = "<island" in
  let find_tag text from =
    let len = String.length text and n = String.length tag in
    let rec go i =
      match String.index_from_opt text i '<' with
      | Some i when i + n > len -> None
      | Some i ->
        if String.sub text i n = tag
           && (i + n = len
               || (match text.[i + n] with
                   | ' ' | '\t' | '\n' | '\r' | '\012' | '/' | '>' -> true
                   | _ -> false))
        then Some i else go (i + 1)
      | None -> None
    in
    if from >= len then None else go from
  in
  let has_tag = function
    | ELit (LitString s, _) -> find_tag s 0 <> None
    | _ -> false in
  if not (List.exists has_tag parts) then parts
  else begin
    let buf = Buffer.create 256 in
    let placed = List.map (fun part ->
        let ofs = Buffer.length buf in
        (match part with
         | ELit (LitString s, _) -> Buffer.add_string buf s
         | _ -> Buffer.add_char buf '\000');
        (ofs, Buffer.length buf, part)) parts in
    let text = Buffer.contents buf in
    let len = String.length text in
    (* The holes and other non-literal parts that start in [a, b). *)
    let holes a b = List.filter_map (fun (ofs, _, part) ->
        match part with
        | ELit (LitString _, _) -> None
        | _ -> if ofs >= a && ofs < b then Some part else None) placed in
    (* The parts of [a, b), with literals cut at its ends. *)
    let slice a b = List.filter_map (fun (ofs, stop, part) ->
        match part with
        | ELit (LitString s, lsp) ->
          let from = max a ofs and til = min b stop in
          if from >= til then None
          else Some (ELit (LitString (String.sub s (from - ofs) (til - from)), lsp))
        | _ -> if ofs >= a && ofs < b then Some part else None) placed in
    let tbl = Lazy.force A.default in
    (* [None] at a position the automaton rejects: the escaping pass reports
       that as an error. *)
    let advance ctx ps = List.fold_left (fun ctx part ->
        match ctx, part with
        | None, _ -> None
        | Some c, ELit (LitString s, _) ->
          (match A.consume_literal tbl c s with
           | Ok o -> Some o.A.ctx | Error _ -> None)
        | Some c, EApp (EVar { txt = "$to_string"; _ }, _, _) ->
          (match A.consume_interp tbl c with
           | Ok (_, _, c) -> Some c | Error _ -> None)
        | Some c, _ -> Some c) (Some ctx) ps in
    (* A span of its own for each generated node.  The typechecker records types
       by span and TIR lowering reads them back, so with one span for all of
       them `to_json` got the template's type (IOList) as its argument's, and
       no compiled program could have an island with props. *)
    let fresh = Desugar_simulation.fresh_span sp in
    let app f args = let s = fresh () in EApp (EVar { txt = f; span = s }, args, s) in
    let str s = ELit (LitString s, fresh ()) in
    let warn ?hint msg =
      desugar_expr_warning ~code:Err.Code.island_tag_invalid ~sp ?hint msg in
    let call name props =
      match props with
      | None -> app "IslandView.island" [str name; str "{}"]
      | Some e ->
        let create () = app (name ^ ".create") [e] in
        app "IslandView.island_ssr" [
          str name;
          app "Json.to_string" [app "to_json" [create ()]];
          app "IOList.to_string" [app (name ^ ".render") [create ()]] ] in
    (* The component call for a tag with these attributes, if it has a usable
       name. *)
    let component attrs =
      let attr n = List.find_opt (fun (a, _, _) -> a = n) attrs in
      match attr "name" with
      | Some (_, a, b) when a < b && holes a b = [] ->
        let name = String.sub text a (b - a) in
        let props = match attr "props" with
          | None -> None
          | Some (_, a, b) ->
            (match holes a b with
             | [EApp (EVar { txt = "$to_string"; _ }, [e], _)] when b - a = 1 -> Some e
             | _ ->
               warn ~hint:(Printf.sprintf
                             "Interpolate one March value as the whole of `props`; \
                              it is passed to `%s.create`." name)
                 (Printf.sprintf
                    "The `props` of the `%s` island is not a single \
                     interpolated value, so the island is rendered without props."
                    name);
               None) in
        List.iter (fun (n, a, b) ->
            if n <> "name" && n <> "props" && holes a b <> [] then
              warn ~hint:"Pass the value in `props`, or put it on an element around the island."
                (Printf.sprintf
                   "An <island> tag has only the attributes `name` and `props`, \
                    so the value of `%s` is not used." n)) attrs;
        Some (call name props)
      | _ ->
        warn ~hint:"Write the component's module name as the literal value of `name`."
          "This <island> has no literal `name`, so ~H cannot tell which \
           component to render. The tag is sent to the browser as it is.";
        None in
    (* An `</island>` directly after a tag that did not end in `/>`. *)
    let skip_closing_tag i =
      let rec ws i =
        if i < len && (text.[i] = ' ' || text.[i] = '\t' || text.[i] = '\n' || text.[i] = '\r')
        then ws (i + 1) else i in
      let j = ws i and closing = "</island>" in
      let n = String.length closing in
      if j + n <= len && String.sub text j n = closing then j + n else i in
    (* Everything before [from] is in [acc], and [ctx] is the context there. *)
    let rec go acc ctx from search =
      let rest () = List.rev (List.rev_append (slice from len) acc) in
      match find_tag text search with
      | None -> rest ()
      | Some i ->
        let before = slice from i in
        (match advance ctx before with
         | None -> rest ()
         | Some at when at.March_ctxesc.Context.state = March_ctxesc.Context.Pcdata ->
           (match html_tag_attrs text (i + String.length tag) with
            | None -> rest ()
            | Some (attrs, close, self_closing) ->
              (match component attrs with
               | None -> go acc ctx from close
               | Some call ->
                 let next = if self_closing then close else skip_closing_tag close in
                 go (call :: List.rev_append before acc) at next next))
         | Some _ -> go acc ctx from (i + String.length tag))
    in
    go [] March_ctxesc.Context.initial 0 0
  end

(** Build an IOList directly from the parts of an ~H sigil interpolation.

    Static string literals are kept as-is.  Dynamic parts (to_string calls)
    are wrapped in Html.escape for auto-escaping.

    Island tags ([<island name='Mod' props=${expr} />]) are recognised and
    replaced with [IslandView.island_ssr(...)] calls that perform SSR.

    Form tags with mutating methods ([<form method="post/put/patch/delete">])
    have a [CSRF.tag_string(conn)] call injected immediately after the opening
    tag, whatever holes the tag has, but only when a [conn] binding is
    lexically in scope (see the B16 note above [csrf_conn_in_scope]).

    The result is:
      IOList.from_list([IOList.from_string("static1"), html_hole(id, e1),
                        IOList.from_string("static2"), ...])
    which produces a multi-segment IOList without building an intermediate
    concatenated string.  A hole whose value is itself an IOList (a nested
    ~H partial) is linked in as is, not flattened. *)
let html_interp_to_iolist (content : expr) (sp : span) : expr =
  let parts = decompose_concat content in
  (* First pass: replace <island> tags with IslandView calls *)
  let parts = process_island_tags parts sp in
  (* Second pass: inject CSRF tokens after mutating <form> opening tags —
     but ONLY when a `conn` binding is lexically in scope (B16: standalone
     templates must never see an injected unbound `conn`). *)
  let parts =
    if !csrf_conn_in_scope then inject_csrf_tokens parts sp else parts in
  (* Third pass: walk the FIXED chunks through the HTML context automaton and
     give each hole the escaper its parse context calls for.

     This is the whole point of the analysis, and it is entirely compile-time.
     Per Samuel et al. (arXiv:2605.16561v1) an interpolation is a single
     transition whose successor depends only on the predecessor context, never
     on the interpolated value; and ~H has no in-template control flow, so
     there are no join points and no fixed point. The context trajectory is
     therefore fully determined by the literal chunks, which are constants
     sitting right here. Nothing survives to runtime but a direct escaper call.

     Three things fall out of the walk:
     - the escaper id per hole (html in element content, a URL scheme
       allowlist at the start of an href, JS inside <script>, and so on);
     - SUBSTITUTIONS — an unquoted attribute value receiving a hole gets a
       quote inserted, and the automaton closes it on the way out, so
       `<div class=${x}>` emits `<div class="..."`>;
     - DIAGNOSTICS for holes no escaper can make safe (an attribute name, an
       element name, a comment interior). Those are hard errors: there is no
       encoding that makes an attacker-chosen attribute name safe. *)
  let tbl = Lazy.force March_ctxesc.Automaton.default in
  let ctx = ref March_ctxesc.Context.initial in
  (* A literal chunk the walk rejected leaves [ctx] where the rejection
     happened, so the terminal check below would report a second, derived
     error ("does not end in a well-formed state") for the same mistake. *)
  let literal_rejected = ref false in
  (* Every part is an IOList: a fixed chunk or an injected String becomes one
     leaf, and a hole is html_hole, whose IOList result lets a nested ~H
     partial be linked in as is instead of flattened into a String (a copy of
     the whole partial per enclosing template). *)
  (* Distinct spans for generated nodes: see the CRITICAL note on the
     cons-list below.  The leaf wrapper gets one too, so its IOList result
     does not share a type_map entry with the String literal inside it. *)
  let uid = ref 1 in
  let uniq_span () =
    let n = !uid in
    incr uid;
    { sp with start_col = sp.start_col + n; end_col = sp.end_col + n }
  in
  let leaf e _psp =
    let s = uniq_span () in
    EApp (EVar { txt = "IOList.from_string"; span = s }, [e], s) in
  let lit s psp = leaf (ELit (LitString s, psp)) psp in
  let parts = List.concat_map (fun part ->
    match part with
    | ELit (LitString s, psp) ->
      (match March_ctxesc.Automaton.consume_literal tbl !ctx s with
       | Ok o -> ctx := o.March_ctxesc.Automaton.ctx; [lit o.March_ctxesc.Automaton.emit psp]
       | Error (msg, _off) ->
         literal_rejected := true;
         desugar_expr_error ~code:Err.Code.template_unsafe_interpolation ~sp:psp msg;
         [part])
    | EApp (EVar { txt = "$to_string"; _ }, args, psp) ->
      let inner =
        match args with
        | [one] -> one
        | _ ->
          (* Unusual arity — keep the to_string call and escape its result. *)
          EApp (EVar { txt = interp_to_string; span = psp }, args, psp)
      in
      (match March_ctxesc.Automaton.consume_interp tbl !ctx with
       | Ok (esc, subst, ctx') ->
         ctx := ctx';
         let id = March_ctxesc.Context.escaper_id esc in
         let call =
           EApp (EVar { txt = "html_hole"; span = psp },
                 [ELit (LitInt id, psp); inner], psp) in
         if subst = "" then [call] else [lit subst psp; call]
       | Error diag ->
         desugar_expr_error ~code:Err.Code.template_unsafe_interpolation ~sp:psp
           ~hint:(Printf.sprintf
                    "This interpolation is %s. Move the dynamic part into a \
                     value position instead."
                    (March_ctxesc.Context.describe !ctx))
           diag;
         [part])
    | _ ->
      (* island_ssr / CSRF injections: markup that is only valid in element
         content. If the walk says we are anywhere else, the template is
         malformed in a way that would splice into a tag. *)
      (if (!ctx).March_ctxesc.Context.state <> March_ctxesc.Context.Pcdata then
         let is_csrf = match part with
           | EApp (EVar { txt; _ }, _, _) -> is_csrf_fn "CSRF.tag_string" txt
           | _ -> false in
         if is_csrf then
           desugar_expr_error ~code:Err.Code.template_fragment_position ~sp
             ~hint:"If a script builds this form, interpolate `CSRF.tag(conn)` \
                    right after its opening tag. If the form is commented out, delete it."
             (Printf.sprintf
                "This template has a mutating <form> that is not in element \
                 content: it is %s. ~H cannot inject its CSRF token there."
                (March_ctxesc.Context.describe !ctx))
         else
           desugar_expr_error ~code:Err.Code.template_fragment_position ~sp
             "A template fragment can only be inserted in element content, not \
              inside a tag or attribute.");
      [leaf part sp]
  ) parts in
  (* A template must not end mid-tag, mid-attribute or mid-comment: whatever
     the caller concatenates next would splice into it, which is exactly the
     composition hazard this analysis exists to stop. *)
  if not !literal_rejected
     && not (March_ctxesc.Automaton.is_valid_terminal !ctx) then
    desugar_expr_error ~code:Err.Code.template_unterminated ~sp
      (Printf.sprintf
         "This ~H template does not end in a well-formed state — it ends %s. \
          Anything concatenated after it would be spliced into that position."
         (March_ctxesc.Context.describe !ctx));
  (* Build the cons-list of parts.
     CRITICAL: every generated node must carry a DISTINCT span.  The
     typechecker records each expression's inferred type in a type_map keyed
     by its span, and the TIR lowerer reads that map to decide which ADT a
     bare constructor belongs to (`ty_of_span span` → "TypeName.Ctor").
     If the inner `Cons`/`Nil` nodes shared the sigil span with the outer
     `IOList.from_list(...)` application, the application's result type
     (`IOList`) would clobber the list's `List(IOList)` type in the map, and
     every `Cons`/`Nil` would lower to the non-existent `IOList.Cons`/`Nil`
     tags — rendering the template as the empty string.  We derive a unique
     span per node by offsetting the columns so the map entries never collide
     while still pointing at (roughly) the sigil's source location. *)
  let list_expr = List.fold_right (fun e acc ->
    let s = uniq_span () in
    ECon ({ txt = "Cons"; span = s }, [e; acc], s)
  ) parts (let s = uniq_span () in ECon ({ txt = "Nil"; span = s }, [], s)) in
  EApp (EVar { txt = "IOList.html_template"; span = sp }, [list_expr], sp)

(* ---- Pipe desugaring ---- *)

(* ---- Predicate qualified-spelling flattening (Task 8 prototype) ────────

   NARROW SLICE ONLY — this does NOT run refinement predicates through the
   general expression desugarer.  It replicates *only* the dotted-path
   flattening [desugar_expr]'s own [EField] arm already applies to ordinary
   call heads (`List.length(_)` → the [EVar] `"List.length"` that
   [Refine_check.qualified_name]/the measure-alias machinery keys on), and
   nothing else: no pipe desugaring, no multi-head-fn desugaring, no
   conn-scope tracking, no sigil expansion, no ELetFn/ELetQ/ELetStar handling.
   A bounded predicate stores its body in a synthetic lambda. Descend into
   that body and leave ordinary lambdas and the other unsupported forms
   untouched. *)
let rec flatten_pred_quals (e : expr) : expr =
  let go = flatten_pred_quals in
  match e with
  | EField (ex, name, sp) ->
    let rec flatten_module_path = function
      | ECon (mod_name, [], _) -> Some mod_name.txt
      | EField (inner, field, _) ->
        (match flatten_module_path inner with
         | Some prefix -> Some (prefix ^ "." ^ field.txt)
         | None -> None)
      | _ -> None
    in
    (match flatten_module_path ex with
     | Some prefix ->
       let qualified_txt = prefix ^ "." ^ name.txt in
       if String.length name.txt > 0 && Char.uppercase_ascii name.txt.[0] = name.txt.[0]
       then ECon ({ txt = qualified_txt; span = sp }, [], sp)
       else EVar { txt = qualified_txt; span = sp }
     | None -> EField (go ex, name, sp))
  | EApp ((EVar { txt; _ } as f), args, sp) when March_ast.Bounded_pred.is_symbol txt ->
    let bound_arg = function
      | ELam (ps, body, lsp) -> ELam (ps, go body, lsp)
      | arg -> go arg
    in
    EApp (f, List.map bound_arg args, sp)
  | EApp (f, args, sp)      -> EApp (go f, List.map go args, sp)
  | ECon (n, args, sp)      -> ECon (n, List.map go args, sp)
  | ETuple (es, sp)         -> ETuple (List.map go es, sp)
  | EAtom (a, args, sp)     -> EAtom (a, List.map go args, sp)
  | EIf (c, t, f, sp)       -> EIf (go c, go t, go f, sp)
  | ERestrict (es, b, sp)   -> ERestrict (List.map go es, go b, sp)
  | EMock (es, h, b, sp)   -> EMock (List.map go es, go h, go b, sp)
  | ECond (arms, sp)        ->
    ECond (List.map (fun (c, b) -> (go c, go b)) arms, sp)
  | EAnnot (ex, ty, sp)     -> EAnnot (go ex, ty, sp)
  | EMatch (s, brs, sp)     ->
    EMatch (go s,
            List.map (fun br ->
                { br with branch_guard = Option.map go br.branch_guard
                        ; branch_body  = go br.branch_body }) brs,
            sp)
  | EBlock (es, sp)         -> EBlock (List.map go es, sp)
  | ELet (b, sp)            -> ELet ({ b with bind_expr = go b.bind_expr }, sp)
  | ERecord (fs, sp)        ->
    ERecord (List.map (fun (n, e) -> (n, go e)) fs, sp)
  | ERecordUpdate (b, fs, sp) ->
    ERecordUpdate (go b, List.map (fun (n, e) -> (n, go e)) fs, sp)
  | ELit _ | EVar _ | EHole _ | EResultRef _ -> e
  | ELam _ | ELetFn _ | ELetQ _ | ELetStar _ | ESend _ | ESpawn _ | EPipe _
  | ESigil _ | EAssert _ | EDbg _ -> e
  | ERefineMsg (inner, msg, sp) -> ERefineMsg (go inner, msg, sp)
  | EProof (pr, sp) -> EProof (map_proof go pr, sp)

(** Structural [ty] walk whose ONLY effect is calling [flatten_pred_quals] on
    every [TyRefine] predicate it finds — mirrors [Desugar.respan_ty]'s shape
    (same constructor set) but respans nothing and touches nothing outside
    the predicate expression.  Wired into every site that carries a surface
    [ty] on the normal (non-derive) desugaring path: fn param/return types,
    `let`-binding annotations (both a block-level [ELet] and a top-level
    [DLet] — see [desugar_decl]'s `DLet` arm), `EAnnot`, and record/variant
    field types.  This is a SUPERSET of everywhere [Refine_check.warn_predicate_ty]
    itself recurses, not an exact match: it also walks a [DType]'s own
    field/variant types, which [Refine_check.warn_predicate_decls] deliberately
    does not (a refinement in a type DEFINITION is checked where the type is
    used, not at the definition site) — covering more than the warning needs
    is harmless, so the extra site stays. *)
(* ---- Refinement aliases ------------------------------------------------

   `type Vec(a, n : Int) = {List(a) | len(_) == n}` (refinement-indexed type
   aliases, specs/lang/refinement-types.md).  Each use is expanded here, in
   [desugar_ty], into the refinement it abbreviates, `Vec(Int, k)` into
   `{List(Int) | len(_) == k}`: type arguments replace the type parameters,
   value arguments (a literal, a name, `+`/`*` of those) replace the value
   parameters in the predicate.  Nothing downstream learns about aliases: the
   refinement checker sees the refinement the author would have written.

   Every conjunct of the expansion carries the message `expected Vec(Int, k)`
   ([March_ast.Refine_msg]), so a violation names the alias as written at the
   use, not its expansion; a conjunct the alias's author gave a message keeps
   theirs.  Each expansion's conjuncts get a span of their own (the use's,
   widened past any real column), so two uses never share a message.

   The table is set per module by [desugar_module] ([with_aliases]). *)
type alias = {
  al_params : name list;            (* every parameter, in order *)
  al_values : (name * ty) list;     (* the value parameters and their sorts *)
  al_rhs : ty;                      (* a [TyRefine] *)
  al_name : name;
}

let alias_table : (string, alias) Hashtbl.t = Hashtbl.create 8
let alias_depth = ref 0

(* Whether [x] is used as a TYPE in [t]: a value argument of an alias
   application (`Vec(Int, c)` inside `Matrix`'s right-hand side) is a value
   use, which is fine. *)
let rec ty_mentions_var (x : string) (t : ty) : bool =
  match t with
  | TyVar n -> n.txt = x
  | TyCon (n, ts) when Hashtbl.mem alias_table n.txt ->
    let a = Hashtbl.find alias_table n.txt in
    (try
       List.exists2
         (fun (p : name) arg ->
           (not (List.exists (fun ((v : name), _) -> v.txt = p.txt) a.al_values)) && ty_mentions_var x arg)
         a.al_params ts
     with Invalid_argument _ -> List.exists (ty_mentions_var x) ts)
  | TyCon (_, ts) | TyTuple ts -> List.exists (ty_mentions_var x) ts
  | TyArrow (a, b) | TyNatOp (_, a, b) -> ty_mentions_var x a || ty_mentions_var x b
  | TyRecord fs -> List.exists (fun (_, t) -> ty_mentions_var x t) fs
  | TyLinear (_, t) | TyScoped t | TyNeeds (t, _) | TyRefine (t, _, _) -> ty_mentions_var x t
  | TyNat _ | TyChan _ -> false

let rec collect_aliases (prefix : string) (decls : decl list) =
  List.iter
    (function
      | DType (_, name, params, TDAlias ((TyRefine _ as rhs), values), _) ->
        let a = { al_params = params; al_values = values; al_rhs = rhs; al_name = name } in
        Hashtbl.replace alias_table name.txt a;
        if prefix <> "" then Hashtbl.replace alias_table (prefix ^ "." ^ name.txt) a
      | DMod (n, _, inner, _) -> collect_aliases (if prefix = "" then n.txt else prefix ^ "." ^ n.txt) inner
      | _ -> ())
    decls

(* A value parameter is not a type: it may appear in the predicate, or as a
   value argument of another alias, never as a type. *)
let check_alias_kinds () =
  Hashtbl.iter
    (fun key (a : alias) ->
      if key = a.al_name.txt then
        match a.al_rhs with
        | TyRefine (base, _, _) ->
          List.iter
            (fun ((v : name), _) ->
              if ty_mentions_var v.txt base then
                desugar_expr_error ~code:Err.Code.alias_kind_mismatch ~sp:v.span
                  (Printf.sprintf "`%s` is a value parameter of `%s`, so it can appear in the predicate or as a value argument, not as a type in `%s`."
                     v.txt a.al_name.txt (show_ty base)))
            a.al_values
        | _ -> ())
    alias_table

let with_aliases (decls : decl list) (f : unit -> 'a) : 'a =
  let saved = Hashtbl.copy alias_table in
  Hashtbl.reset alias_table;
  collect_aliases "" decls;
  check_alias_kinds ();
  Fun.protect ~finally:(fun () -> Hashtbl.reset alias_table; Hashtbl.iter (Hashtbl.replace alias_table) saved) f

let is_value_param (a : alias) (n : string) = List.exists (fun ((v : name), _) -> v.txt = n) a.al_values

let rec subst_tyvars (env : (string * ty) list) (t : ty) : ty =
  let go = subst_tyvars env in
  match t with
  | TyVar n -> (match List.assoc_opt n.txt env with Some t' -> t' | None -> t)
  | TyCon (n, ts) -> TyCon (n, List.map go ts)
  | TyArrow (a, b) -> TyArrow (go a, go b)
  | TyTuple ts -> TyTuple (List.map go ts)
  | TyRecord fs -> TyRecord (List.map (fun (n, t) -> (n, go t)) fs)
  | TyLinear (l, t) -> TyLinear (l, go t)
  | TyScoped t -> TyScoped (go t)

  | TyNeeds (t, es) -> TyNeeds (go t, es)
  | TyNatOp (op, a, b) -> TyNatOp (op, go a, go b)
  | TyRefine (b, v, e) -> TyRefine (go b, v, e)
  | TyNat _ | TyChan _ -> t

(* Substitute [env]'s expressions for free variables of a predicate.  A
   lambda (also a bounded quantifier's binder) shadows. *)
let rec subst_pred (env : (string * expr) list) (e : expr) : expr =
  if env = [] then e
  else
    let go = subst_pred env in
    match e with
    | EVar n -> (match List.assoc_opt n.txt env with Some r -> r | None -> e)
    | EApp (f, args, sp) -> EApp (go f, List.map go args, sp)
    | ELam (ps, body, sp) ->
      let bound = List.map (fun (p : param) -> p.param_name.txt) ps in
      ELam (ps, subst_pred (List.filter (fun (x, _) -> not (List.mem x bound)) env) body, sp)
    | ETuple (es, sp) -> ETuple (List.map go es, sp)
    | ECon (c, es, sp) -> ECon (c, List.map go es, sp)
    | EField (x, f, sp) -> EField (go x, f, sp)
    | EIf (c, a, b, sp) -> EIf (go c, go a, go b, sp)
    | EAnnot (x, t, sp) -> EAnnot (go x, t, sp)
    | ERefineMsg (x, m, sp) -> ERefineMsg (go x, m, sp)
    | ERecord (fs, sp) -> ERecord (List.map (fun (n, x) -> (n, go x)) fs, sp)
    | EBlock (es, sp) -> EBlock (List.map go es, sp)
    | _ -> e

(* A value argument as an expression: `3`, `n`, `n + 1`, `2 * n`. *)
let rec value_of_ty (sp : span) (t : ty) : expr option =
  match t with
  | TyNat k -> Some (ELit (LitInt k, sp))
  | TyVar n -> Some (EVar n)
  | TyNatOp (op, a, b) -> (
    match value_of_ty sp a, value_of_ty sp b with
    | Some a, Some b ->
      let f = match op with NatAdd -> "+" | NatMul -> "*" in
      Some (EApp (EVar { txt = f; span = sp }, [ a; b ], sp))
    | _ -> None)
  | _ -> None

let rec conjuncts (e : expr) : expr list =
  match e with
  | EApp (EVar { txt = "&&"; _ }, [ a; b ], _) -> conjuncts a @ conjuncts b
  | e -> [ e ]

let and_all (sp : span) = function
  | [] -> ELit (LitBool true, sp)
  | c :: cs -> List.fold_left (fun acc c -> EApp (EVar { txt = "&&"; span = sp }, [ acc; c ], sp)) c cs

let with_top_span (sp : span) (e : expr) : expr =
  match e with
  | EVar n -> EVar { n with span = sp }
  | EApp (f, args, _) -> EApp (f, args, sp)
  | ELit (l, _) -> ELit (l, sp)
  | EIf (c, a, b, _) -> EIf (c, a, b, sp)
  | EField (x, f, _) -> EField (x, f, sp)
  | e -> e

(* The predicate in `_` form: a named binder is renamed to `_`. *)
let underscore_form (binder : name option) (e : expr) : expr =
  match binder with
  | Some v when v.txt <> "_" -> subst_pred [ (v.txt, EVar { v with txt = "_" }) ] e
  | _ -> e

let expand_alias (a : alias) (use : name) (args : ty list) : ty option =
  let sp = use.span in
  let fail ~code msg = desugar_expr_error ~code ~sp msg; None in
  if List.length args <> List.length a.al_params then
    fail ~code:Err.Code.type_arity
      (Printf.sprintf "`%s` takes %d parameter%s (%s), but %d %s given here."
         a.al_name.txt (List.length a.al_params) (if List.length a.al_params = 1 then "" else "s")
         (String.concat ", " (List.map (fun (n : name) -> n.txt) a.al_params))
         (List.length args) (if List.length args = 1 then "is" else "are"))
  else
    let pairs = List.combine a.al_params args in
    let bad =
      List.find_map
        (fun ((p : name), arg) ->
          let value = is_value_param a p.txt in
          match value, arg with
          | true, _ when value_of_ty sp arg = None ->
            Some (Printf.sprintf "`%s` of `%s` is a value parameter: pass a value here (a number, a name, or `+`/`*` of those), not the type `%s`."
                    p.txt a.al_name.txt (show_ty arg))
          | false, (TyNat _ | TyNatOp _) ->
            Some (Printf.sprintf "`%s` of `%s` is a type parameter: pass a type here, not the value `%s`."
                    p.txt a.al_name.txt (show_ty arg))
          | _ -> None)
        pairs
    in
    match bad with
    | Some msg -> fail ~code:Err.Code.alias_kind_mismatch msg
    | None ->
      (* In the base type a value parameter can only be a nested alias's
         value argument, so it is replaced by this use's argument as written. *)
      let tys = List.map (fun ((p : name), t) -> (p.txt, t)) pairs in
      let vals =
        List.filter_map
          (fun ((p : name), t) -> if is_value_param a p.txt then Option.map (fun e -> (p.txt, e)) (value_of_ty sp t) else None)
          pairs
      in
      match a.al_rhs with
      | TyRefine (base, binder, pred) ->
        let shown = show_ty (TyCon (use, args)) in
        let msg = "expected " ^ shown in
        let pred = subst_pred vals (underscore_form binder pred) in
        let cs =
          List.mapi
            (fun i c ->
              (* A span no source text has: the use's, widened past any real
                 column, distinct per conjunct ([March_ast.Refine_msg]). *)
              let csp = { sp with end_col = sp.end_col + 100_000 + i } in
              match c with
              | ERefineMsg (inner, m, _) -> ERefineMsg (with_top_span csp inner, m, csp)
              | c -> ERefineMsg (with_top_span csp c, msg, csp))
            (conjuncts pred)
        in
        Some (TyRefine (subst_tyvars tys base, None, and_all sp cs))
      | _ -> None

let rec desugar_ty (t : ty) : ty =
  match t with
  | TyCon (n, args) when Hashtbl.mem alias_table n.txt ->
    let a = Hashtbl.find alias_table n.txt in
    if !alias_depth > 32 then begin
      desugar_expr_error ~code:Err.Code.recursive_type_alias ~sp:n.span
        (Printf.sprintf "`%s` expands into itself." n.txt);
      TyCon (n, args)
    end
    else (
      match expand_alias a n (List.map desugar_ty args) with
      | Some t' ->
        incr alias_depth;
        Fun.protect ~finally:(fun () -> decr alias_depth) (fun () -> desugar_ty t')
      (* Reported; the alias's base type keeps later passes from
         repeating the error. *)
      | None -> (match a.al_rhs with TyRefine (base, _, _) -> desugar_ty base | t -> t))
  | TyCon (n, args)    -> TyCon (n, List.map desugar_ty args)
  | TyVar _            -> t
  | TyArrow (a, b)     -> TyArrow (desugar_ty a, desugar_ty b)
  | TyTuple ts         -> TyTuple (List.map desugar_ty ts)
  | TyRecord fs        -> TyRecord (List.map (fun (n, t) -> (n, desugar_ty t)) fs)
  | TyLinear (l, t)    -> TyLinear (l, desugar_ty t)
  | TyScoped u         -> TyScoped (desugar_ty u)

  | TyNeeds (u, es)         -> TyNeeds (desugar_ty u, es)
  | TyNat _            -> t
  | TyNatOp (op, a, b) -> TyNatOp (op, desugar_ty a, desugar_ty b)
  | TyChan _           -> t
  | TyRefine (t, n, e) ->
    (* Author-written conjunct messages leave the predicate here, for the
       refinement checker's diagnostics only ([March_ast.Refine_msg]). *)
    let e = flatten_pred_quals (March_ast.Refine_msg.strip e) in
    (match desugar_ty t with
     (* A refinement of an alias (`{Vec(Int, n) | p}`): one refinement whose
        predicate is both, over `_`. *)
     | TyRefine (base, inner_binder, inner) ->
       let sp = March_ast.Refine_msg.span_of e in
       TyRefine (base, None,
                 EApp (EVar { txt = "&&"; span = sp },
                       [ underscore_form inner_binder inner; underscore_form n e ], sp))
     | t' -> TyRefine (t', n, e))

(** Desugar [EPipe (l, r, sp)] → [EApp (r, [l], sp)].
    Works recursively; all other nodes are walked to catch nested pipes. *)
(* ---- Property-test reports ────────────────────────────────────────────

   `Check.all(g, fn xs -> ...)` and `Check.all_with(g, fn xs -> ..., cfg)`
   become `Check.all_reported(g, prop, cfg, header, names)`: [header] is the
   rendered `-- TEST FAILURE --` header with the call under a caret
   (lib/errors/test_report.ml), [names] the property's parameter name, or
   the names a single-arm `match` on it binds when it takes a tuple apart
   (`fn pair -> match pair do (a, b) -> ... end`).  Check prints the shrunk
   input by those names.  A plain rewrite to a March call, so the
   interpreter and compiled tests print the same report.

   Not done in a module that declares its own `Check` (the stdlib's own
   file, or a user's), where the name may not be the stdlib's. *)
let own_check_module = ref false

let property_names (prop : expr) : string list =
  match prop with
  | ELam ([ p ], body, _) ->
    let pname = p.param_name.txt in
    let rec strip = function
      | EBlock ([ e ], _) -> strip e
      | e -> e in
    let pat_name = function
      | PatVar n -> Some n.txt
      | PatWild _ -> Some "_"
      | _ -> None in
    (match strip body with
     | EMatch (EVar { txt; _ }, [ { branch_pat = PatTuple (ps, _); branch_guard = None; _ } ], _)
       when txt = pname ->
       let names = List.filter_map pat_name ps in
       if List.length names = List.length ps then names else [ pname ]
     | _ -> if pname = "_" then [] else [ pname ])
  | _ -> []

let rewrite_property_call (f : expr) (args : expr list) (sp : span) : expr option =
  if !own_check_module then None
  else
    let reported fsp g prop cfg =
      let header =
        March_errors.Test_report.header ~code:Err.Code.property_failed ~span:sp
          "This property does not hold." in
      let names =
        List.fold_right (fun n acc ->
          ECon ({ txt = "Cons"; span = sp }, [ ELit (LitString n, sp); acc ], sp))
          (property_names prop) (ECon ({ txt = "Nil"; span = sp }, [], sp)) in
      Some (EApp (EVar { txt = "Check.all_reported"; span = fsp },
                  [ g; prop; cfg; ELit (LitString header, sp); names ], sp))
    in
    match f, args with
    | EVar { txt = "Check.all"; span = fsp }, [ g; (ELam _ as prop) ] ->
      reported fsp g prop (EApp (EVar { txt = "Check.default_config"; span = fsp }, [], sp))
    | EVar { txt = "Check.all_with"; span = fsp }, [ g; (ELam _ as prop); cfg ] ->
      reported fsp g prop cfg
    | _ -> None

(* ---- `~dl` literals are evaluated once ----

   A `~dl"..."` literal is a constant: its text is fixed, and
   `Datalog.of_string_exn` of it is the same program every time.  Left where
   it stands it would be parsed and compiled again on each evaluation, about
   as much work as running a small program.  So each literal moves to a
   private zero-argument function of the module it stands in, named
   [dl_once_prefix ^ n], and the literal becomes a call of it.  Compiled code
   computes such a function's result once and keeps it
   ([Tir_names.is_once_fn], [Llvm_toplevel.emit_fn]).

   [dl_hoist] is the innermost module's list of those functions, newest
   first; [None] outside a module (a REPL expression), where the literal
   stays a plain call. *)
let dl_once_prefix = "$dl"
let dl_hoist : decl list ref option ref = ref None
let dl_counter = ref 0

let with_dl_hoist (f : unit -> 'a) : 'a * decl list =
  let saved = !dl_hoist in
  let acc = ref [] in
  dl_hoist := Some acc;
  match f () with
  | r -> dl_hoist := saved; (r, List.rev !acc)
  | exception e -> dl_hoist := saved; raise e

(* The call that stands for a `~dl` literal: of a new once-function when a
   module is collecting them and the text is a plain literal, of
   `Datalog.of_string_exn` itself otherwise. *)
let dl_literal_call (content : expr) (sp : span) : expr =
  let call = EApp (EVar { txt = "Datalog.of_string_exn"; span = sp }, [content], sp) in
  match !dl_hoist, content with
  | Some acc, ELit (LitString _, _) ->
    let name = Printf.sprintf "%s%d" dl_once_prefix !dl_counter in
    incr dl_counter;
    let fn_name = { txt = name; span = sp } in
    let def =
      { fn_name; fn_vis = Private; fn_doc = None; fn_attrs = [];
        fn_ret_ty = Some (TyCon ({ txt = "Datalog.DlProgram"; span = sp }, []));
        fn_bounds = []; fn_attr_args = []; fn_needs = None;
        fn_clauses = [{ fc_params = []; fc_guard = None; fc_body = call;
                        fc_span = sp; fc_params_span = sp }] } in
    acc := DFn (def, sp) :: !acc;
    EApp (EVar fn_name, [], sp)
  | _ -> call

let rec desugar_expr (e : expr) : expr =
  match e with
  (* --- Pipe: x |> f(a,b)  ⟶  f(x,a,b) --- *)
  (* Elixir-style pipe: the LHS becomes the FIRST argument of the RHS.
     When the RHS is already an application, prepend the LHS to its
     argument list so we get a single saturated call instead of a
     curried (partial-apply) chain. *)
  | EPipe (l, r, sp) ->
    let l' = desugar_expr l in
    let r' = desugar_expr r in
    (match r' with
     | EApp (f, args, _) -> EApp (f, l' :: args, sp)
     | ECond (arms, cond_sp) ->
       (* x |> match do Pat -> body end  ⟶  match x do Pat -> body end
          Convert cond-arm exprs to patterns for the LHS scrutinee. *)
       let rec expr_to_pat e = match e with
         | ECon (name, args, _) -> PatCon (name, List.map expr_to_pat args)
         | EVar name -> PatVar name
         | ELit (lit, litsp) -> PatLit (lit, litsp)
         | EAtom (a, args, epsp) -> PatAtom (a, List.map expr_to_pat args, epsp)
         | ETuple (es, epsp) -> PatTuple (List.map expr_to_pat es, epsp)
         | _ ->
           desugar_expr_error ~code:Err.Code.pipe_match_pattern ~sp
             ~hint:"Only constructors, variables, literals, and tuples are \
                    allowed as match arms in a `|>` pipe expression."
             "pipe-to-match: expression cannot be used as a pattern here.";
           (* Error recovery (context path): a wildcard keeps the branch
              well-formed; compilation aborts on the reported error. *)
           PatWild sp
       in
       let branches = List.map (fun (cond_e, body) ->
           { branch_pat = expr_to_pat cond_e
           ; branch_guard = None
           ; branch_body = body }) arms in
       EMatch (l', branches, cond_sp)
     | EMatch (_, branches, match_sp) ->
       (* B6: `x |> (match scrut do ... end)` used to silently DISCARD
          `scrut` and match on `x` instead — verified silent wrong code.
          The supported scrutinee-less form (`x |> (match do ... end)`)
          parses as ECond and is handled above; an explicit scrutinee
          here is always a mistake, so report it. *)
       desugar_expr_error ~code:Err.Code.pipe_into_match ~sp:match_sp
         ~hint:"The piped value becomes the scrutinee. Use \
                `x |> (match do pat -> ... end)` (no scrutinee), or write \
                `match x do ... end` directly."
         "piping into a match discards its scrutinee; write `match x do ... end` instead";
       (* Error recovery (context path): keep the historical shape so
          downstream passes see a well-formed tree; compilation aborts on
          the reported error. *)
       EMatch (l', branches, match_sp)
     | _ -> EApp (r', [l'], sp))

  (* --- Recurse into all other nodes --- *)
  | ELit _ | EVar _ | EHole _ | EResultRef _ -> e
  | EDbg (None, _) -> e
  | EDbg (Some inner, sp) -> EDbg (Some (desugar_expr inner), sp)

  (* Collapse a `++` chain into three-way concats before the generic EApp path.
     `a ++ b ++ c ++ d ++ e` parses left-deep, so evaluating it link by link
     allocates k-1 intermediates and re-copies the growing prefix at each one --
     O(k^2) bytes for k parts.  Folding in groups of three brings that to
     ceil((k-1)/2) allocations, halving both at k=3 and k=5.

     Placed HERE, in desugar, rather than in the parser or in TIR:
       - the parser is the wrong place; PR #90 showed that changing the AST
         interpolation shape silently broke the formatter's `"${...}"`
         reconstruction and disabled `~H` HTML escaping;
       - the formatter runs on the PARSED module, before desugar, so it never
         sees this rewrite;
       - `~H` lowering (html_interp_to_iolist) runs in the ESigil arm, which
         decomposes the chain itself and never reaches this arm;
       - TIR is ANF, so by then the chain is let-bound temporaries with dec_rc
         interleaved -- a liveness analysis rather than a tree rewrite.

     Two-part chains are left alone: `a ++ b` is already one allocation and one
     copy pass, so there is nothing to save. *)
  | EApp (EVar { txt = "++"; _ }, [_; _], sp) when concat_chain_len e >= 3 ->
    let parts = List.map desugar_expr (decompose_concat e) in
    fold_concat3 parts sp

  | EApp (f, args, sp) ->
    let f' = desugar_expr f in
    let args' = List.map desugar_expr args in
    (* When a qualified constructor reference (e.g. Result.Error, desugared
       from EField to ECon("Result.Error",[],_)) is applied to arguments,
       fold the args directly into the ECon so the typechecker and eval see a
       proper constructor application rather than a function call. *)
    (match f' with
     | ECon (name, [], _) when String.contains name.txt '.' ->
       ECon (name, args', sp)
     | _ ->
       match rewrite_property_call f' args' sp with
       | Some e -> e
       | None -> EApp (f', args', sp))

  | ECon (name, args, sp) ->
    ECon (name, List.map desugar_expr args, sp)

  | ELam (ps, body, sp) ->
    let body' =
      with_conn_scope (lam_params_bind_conn ps) (fun () -> desugar_expr body) in
    ELam (ps, body', sp)

  | EBlock (es, sp) ->
    (* `let conn = ...` brings `conn` into scope for the REST of the block —
       walk statements in order, enabling the CSRF conn gate once a binding
       of `conn` has been seen. Restore on exit (block-scoped). *)
    with_conn_scope false (fun () ->
      (* Explicit recursion: statement order matters for the scope scan
         (List.map's application order is unspecified). *)
      let rec go acc = function
        | [] -> List.rev acc
        | stmt :: rest ->
          let stmt' = desugar_expr stmt in
          (match stmt' with
           | ELet (b, _) when pat_binds_conn b.bind_pat ->
             csrf_conn_in_scope := true
           | _ -> ());
          go (stmt' :: acc) rest
      in
      EBlock (go [] es, sp))

  | ELet (b, sp) ->
    ELet ({ b with bind_expr = desugar_expr b.bind_expr
                  ; bind_ty  = Option.map desugar_ty b.bind_ty }, sp)

  | EMatch (scrut, branches, sp) ->
    let branches' = List.map (fun br ->
        with_conn_scope (pat_binds_conn br.branch_pat) (fun () ->
          { br with branch_guard = Option.map desugar_expr br.branch_guard
                  ; branch_body  = desugar_expr br.branch_body })) branches in
    EMatch (desugar_expr scrut, branches', sp)

  | ETuple (es, sp) ->
    ETuple (List.map desugar_expr es, sp)

  | ERecord (fields, sp) ->
    ERecord (List.map (fun (n, ex) -> (n, desugar_expr ex)) fields, sp)

  | ERecordUpdate (base, fields, sp) ->
    ERecordUpdate (desugar_expr base,
                   List.map (fun (n, ex) -> (n, desugar_expr ex)) fields,
                   sp)

  | EField (ex, name, sp) ->
    (* Desugar module member access: A.B.fn(...) → EVar "A.B.fn"
       If the base is a chain of ECon/EField that looks like a module path,
       flatten it into a single qualified name.
       When the field name is uppercase (a constructor), emit ECon so that the
       typechecker resolves it through the constructor table rather than vars. *)
    let rec flatten_module_path = function
      | ECon (mod_name, [], _) -> Some mod_name.txt
      | EField (inner, field, _) ->
        (match flatten_module_path inner with
         | Some prefix -> Some (prefix ^ "." ^ field.txt)
         | None -> None)
      | _ -> None
    in
    (match flatten_module_path ex with
     | Some prefix ->
       let qualified_txt = prefix ^ "." ^ name.txt in
       if String.length name.txt > 0 && Char.uppercase_ascii name.txt.[0] = name.txt.[0]
       then ECon ({ txt = qualified_txt; span = sp }, [], sp)
       else EVar { txt = qualified_txt; span = sp }
     | None -> EField (desugar_expr ex, name, sp))

  | EIf (cond, t, f, sp) ->
    EIf (desugar_expr cond, desugar_expr t, desugar_expr f, sp)
  | ERestrict (es, b, sp) ->
    ERestrict (List.map desugar_expr es, desugar_expr b, sp)
  | EMock (es, h, b, sp) ->
    EMock (List.map desugar_expr es, desugar_expr h, desugar_expr b, sp)

  | ECond (arms, sp) ->
    ECond (List.map (fun (cond_e, body) -> (desugar_expr cond_e, desugar_expr body)) arms, sp)

  | EAnnot (ex, ty, sp) ->
    EAnnot (desugar_expr ex, desugar_ty ty, sp)

  | EAtom (a, args, sp) ->
    EAtom (a, List.map desugar_expr args, sp)

  | ESend (cap, msg, sp) ->
    ESend (desugar_expr cap, desugar_expr msg, sp)

  | ESpawn (actor, sp) ->
    ESpawn (desugar_expr actor, sp)

  | ELetFn (name, params, ret_ty, body, sp) ->
    let body' =
      with_conn_scope (lam_params_bind_conn params)
        (fun () -> desugar_expr body) in
    ELetFn (name, params, ret_ty, body', sp)

  | ELetQ (p, result, cont, sp) ->
    (* `let? conn = ...` binds `conn` for the continuation only. *)
    let result' = desugar_expr result in
    let cont' =
      with_conn_scope (pat_binds_conn p) (fun () -> desugar_expr cont) in
    ELetQ (p, result', cont', sp)

  | ELetStar (p, result, cont, sp) ->
    (* Same conn-scope treatment as ELetQ above -- desugar only, no
       rewriting into a flat_map/lambda/match tree here.  ELetStar stays a
       first-class AST node through typecheck (which resolves WHICH
       `flat_map` applies, from the RHS's inferred type) and is only
       expanded at TIR-lowering time (lib/tir/lower.ml), mirroring how
       ELetQ's own match-based expansion happens at lowering, not here. *)
    let result' = desugar_expr result in
    let cont' =
      with_conn_scope (pat_binds_conn p) (fun () -> desugar_expr cont) in
    ELetStar (p, result', cont', sp)

  | EAssert (e, sp) ->
    EAssert (desugar_expr e, sp)
  | EProof (pr, sp) -> EProof (map_proof desugar_expr pr, sp)

  | ERefineMsg (inner, msg, sp) -> ERefineMsg (desugar_expr inner, msg, sp)

  | ESigil (name, content, sp) ->
    let content' = desugar_expr content in
    if name = "H" then
      (* Desugar ~H"..." → IOList.from_strings([parts...])
         Decompose the ++ chain into segments, wrap dynamic parts in
         Html.escape, and build a multi-segment IOList directly. *)
      html_interp_to_iolist content' sp
    else begin
      (* Other sigils: ~R"..." → Sigil.r(content), ~xml"..." → Sigil.xml(content), etc.
      
         These hand the handler a single ALREADY-CONCATENATED string, which it
         then PARSES. So an interpolated value is spliced into the source text
         before parsing and can change the parsed STRUCTURE, not just a value
         in it. Demonstrated on every shipped handler:

           ~xml"<user><name>${v}</name></user>"
             v = "</name><admin>true</admin><name>"
             -> <user><name/><admin>true</admin><name/></user>   3 children

           ~toml"name = \"${v}\""   -> injects a whole new key
           ~yaml"name: ${v}"        -> injects a whole new key

         ~H solves its version of this by escaping per parse context, but ~H
         must emit TEXT and has no alternative. These sigils produce a parsed
         STRUCTURE, so the sound fix is to supply values as data rather than as
         source text — the parameterisation analogue — not a second family of
         escapers. YAML in particular cannot be made safe by escaping in any way
         worth trusting.

         Until a handler offers that, interpolation here is refused. It is used
         nowhere: across the compiler, bastion, forgepm, conduit, depot and
         march_doc there are six uses of these sigils, all in this repo's own
         tests, and NONE with interpolation. *)
      let parts = decompose_concat content' in
      let has_hole =
        List.exists
          (function
            | EApp (EVar { txt = "$to_string"; _ }, _, _) -> true
            | _ -> false)
          parts
      in
      if has_hole then
        desugar_expr_error ~code:Err.Code.sigil_interpolation ~sp
          ~hint:("Build the value programmatically instead — e.g. parse a "
                 ^ "literal document and set fields on it — so the "
                 ^ "interpolated value is data rather than source text.")
          (Printf.sprintf
             "Cannot interpolate into a ~%s sigil. Its content is parsed, so an \
              interpolated value would be spliced into the source text and could \
              change the parsed structure rather than appear as a value in it."
             name);
      (* `~dl` is the one sigil whose handler is not in `Sigil`: `stdlib/sigil.march`
         is loaded for every program, and a call from it into `Datalog` changes
         which stdlib lemmas a check of `stdlib/list.march` re-proves
         (specs/todos/2026-12-25-lemma-digest-entry-file-reach.md). *)
      match String.lowercase_ascii name with
      | "dl" when not has_hole -> dl_literal_call content' sp
      | "dl" -> EApp (EVar { txt = "Datalog.of_string_exn"; span = sp }, [content'], sp)
      | n -> EApp (EVar { txt = "Sigil." ^ n; span = sp }, [content'], sp)
    end

(* ---- Multi-head fn desugaring ---- *)

(** Desugar a [fn_def] that may have multiple clauses (or pattern params)
    into one that always has exactly one clause with only [FPNamed] params.

    Strategy:
    - Count params by looking at the first clause (all clauses must have
      the same arity — a later validation pass can enforce this).
    - Generate fresh arg names [__arg0 … __argN].
    - Build a tuple scrutinee if arity > 1, otherwise use the single arg.
    - Build one [branch] per clause, turning its [fn_param list] into a
      [PatTuple] (or direct pattern for arity 1), plus the clause guard.
    - The body of the merged clause is [EMatch(scrutinee, branches)].
    - If there is only one clause AND it is trivial (all named params, no
      guard), skip the match and return as-is — no-op for simple functions. *)

(** Apply [desugar_ty] to every param type and the return type of [def],
    without touching bodies/guards/params otherwise — a pure pre-pass so the
    branches below (which only ever rewrite bodies/guards) don't need their
    own copy of this. *)
let desugar_fn_def_tys ?(scoped_ok = true) (def : fn_def) : fn_def =
  (* `f : scoped H -> r` (ocap phase 8b): the marker leaves the type here and
     becomes the attribute "scoped_param:<index>" ([Ast.scoped_params_of_attrs]),
     so no later pass sees [TyScoped] in a well-formed program.  One written
     anywhere else stays, and the typechecker reports it. *)
  let scoped = ref [] in
  let param_ty i (t : ty option) : ty option =
    let t = match t with
      | Some (TyArrow (TyScoped d, r)) when scoped_ok ->
        if not (List.mem i !scoped) then scoped := i :: !scoped;
        Some (TyArrow (d, r))
      (* with a capture set on the callback (ocap phase 8c-2):
         `f : scoped H -> r needs c` *)
      | Some (TyNeeds (TyArrow (TyScoped d, r), es)) when scoped_ok ->
        if not (List.mem i !scoped) then scoped := i :: !scoped;
        Some (TyNeeds (TyArrow (d, r), es))
      | t -> t
    in
    Option.map desugar_ty t
  in
  let desugar_fn_param i = function
    | FPNamed p        -> FPNamed { p with param_ty = param_ty i p.param_ty }
    | FPDefault (p, e) -> FPDefault ({ p with param_ty = param_ty i p.param_ty }, e)
    | FPPat _ as p     -> p
  in
  let clauses =
    List.map (fun c -> { c with fc_params = List.mapi desugar_fn_param c.fc_params }) def.fn_clauses in
  { def with
    fn_ret_ty  = Option.map desugar_ty def.fn_ret_ty;
    fn_attrs   = def.fn_attrs
                 @ List.map (fun i -> Printf.sprintf "scoped_param:%d" i) (List.sort compare !scoped);
    fn_clauses = clauses }

(* The type of a parameter without its refinements, or [None] if it says
   something that holds for one head only (linear, a capture set). *)
let rec base_ty (t : ty) : ty option =
  let all ts =
    List.fold_right (fun t acc ->
        match base_ty t, acc with Some t, Some ts -> Some (t :: ts) | _ -> None) ts (Some []) in
  match t with
  | TyRefine (t, _, _) -> base_ty t
  | TyCon (n, ts) -> Option.map (fun ts -> TyCon (n, ts)) (all ts)
  | TyTuple ts -> Option.map (fun ts -> TyTuple ts) (all ts)
  | TyArrow (a, b) ->
    (match base_ty a, base_ty b with Some a, Some b -> Some (TyArrow (a, b)) | _ -> None)
  | TyRecord fs ->
    Option.map (fun ts -> TyRecord (List.map2 (fun (n, _) t -> (n, t)) fs ts)) (all (List.map snd fs))
  | TyVar _ | TyNat _ | TyNatOp _ | TyChan _ -> Some t
  | TyLinear _ | TyNeeds _ | TyScoped _ -> None

(* [Some pairs] if two types read the same but for the letters of their type
   variables, which [pairs] lists. *)
let rec same_shape (a : ty) (b : ty) : (string * string) list option =
  let all xs ys =
    if List.length xs <> List.length ys then None
    else
      List.fold_left2 (fun acc x y ->
          match acc, same_shape x y with Some l, Some m -> Some (m @ l) | _ -> None) (Some []) xs ys in
  match a, b with
  | TyVar x, TyVar y -> Some [ (x.txt, y.txt) ]
  | TyCon (n, xs), TyCon (m, ys) when n.txt = m.txt -> all xs ys
  | TyTuple xs, TyTuple ys -> all xs ys
  | TyArrow (x, r), TyArrow (y, q) -> all [ x; r ] [ y; q ]
  | TyRecord xs, TyRecord ys when List.map (fun (n, _) -> n.txt) xs = List.map (fun (n, _) -> n.txt) ys ->
    all (List.map snd xs) (List.map snd ys)
  | TyNat x, TyNat y when x = y -> Some []
  | TyNatOp (o, x, r), TyNatOp (o', y, q) when o = o' -> all [ x; r ] [ y; q ]
  | TyChan _, TyChan _ when a = b -> Some []
  | _ -> None

let rec ty_span ~default (t : ty) : span =
  match t with
  | TyCon (n, _) | TyVar n -> n.span
  | TyArrow (t, _) | TyTuple (t :: _) | TyRecord ((_, t) :: _) -> ty_span ~default t
  | _ -> default

(* The type that the heads of a function give their [i]th parameter, and the
   annotations that read otherwise: another name for the type, or a mistake.
   Only the typechecker can tell. *)
let merged_param_ty (clauses : fn_clause list) (i : int) : ty option * ty list =
  let written =
    List.filter_map (fun (c : fn_clause) ->
        match List.nth_opt c.fc_params i with
        | Some (FPNamed p | FPDefault (p, _)) when p.param_lin = Unrestricted -> Option.bind p.param_ty base_ty
        | _ -> None) clauses in
  match written with
  | [] -> (None, [])
  | t :: rest -> (Some t, List.filter (fun u -> same_shape t u = None) rest)

let desugar_fn_def ?scoped_ok (def : fn_def) (fn_span : span) : fn_def =
  let def = desugar_fn_def_tys ?scoped_ok def in
  let def = { def with fn_attr_args = List.map (fun (name, args) ->
    if name = "local_delivery" then (name, List.map desugar_expr args) else (name, args)) def.fn_attr_args } in
  let clauses = def.fn_clauses in
  match clauses with
  | [] -> def   (* degenerate — validation pass will catch this *)

  | [only] when clause_is_trivial only ->
    (* Fast path: single clause, all named params, no guard — nothing to do
       except recursively desugar the body. *)
    let only' =
      with_conn_scope (params_bind_conn only.fc_params) (fun () ->
        { only with fc_body = desugar_expr only.fc_body
                  ; fc_guard = Option.map desugar_expr only.fc_guard })
    in
    { def with fn_clauses = [only'] }

  | [only]
    when (only.fc_guard = None || is_class_constraint_guard only.fc_guard)
      && List.for_all
           (function FPNamed _ | FPPat (PatVar _) | FPDefault _ -> true
                   | FPPat _ -> false)
           only.fc_params ->
    (* Fast path for a single clause whose only "non-trivial" params are
       [FPDefault] (e.g. a default-arg function defined inside a nested
       module, which [expand_defaults_decl] does not reach — it only runs on
       top-level decls).  Strip the defaults to plain named params and take
       the fast path, so the function keeps its real signature instead of
       being routed through the general param-tuple [EMatch] path.

       The general path boxes every parameter into a synthesised tuple
       (`let $t = (a, …) in case $t of Tuple(…)`).  When such a function also
       takes a type-erased closure parameter, that tuple adapter mismanages
       the closure's refcount and frees it before its call — a use-after-free
       (observed in bastion's Form.Wrapper.render via CSRF.tag). Top-level
       default-arg fns avoid this because they ARE expanded (their `$N`
       arities have plain named params); this brings nested ones in line.

       Default *values* are dropped here, matching the pre-existing behaviour
       of the general path (the synthesised tuple match also requires every
       argument to be supplied — nested default-arg dispatch was never wired
       up). *)
    let strip = function FPDefault (p, _) -> FPNamed p | other -> other in
    let only' =
      with_conn_scope (params_bind_conn only.fc_params) (fun () ->
        { only with fc_params = List.map strip only.fc_params
                  ; fc_body = desugar_expr only.fc_body
                  ; fc_guard = Option.map desugar_expr only.fc_guard })
    in
    { def with fn_clauses = [only'] }

  | first :: _ ->
    (* Ghost parameters need the fast path: the general path below matches on
       a tuple of every argument, which would make a ghost one runtime data. *)
    (match List.find_map (fun (c : fn_clause) ->
         List.find_map (function
             | FPNamed { param_lin = Ghost; param_name; _ } -> Some param_name
             | _ -> None) c.fc_params) clauses with
     | Some param_name ->
       desugar_expr_error ~code:Err.Code.ghost_misuse ~sp:param_name.span
         ~hint:"Write one clause with named parameters and no `when` guard, and \
                match on the runtime arguments in the body."
         (Printf.sprintf "`%s` is a ghost parameter of a function with several \
                          clauses, a pattern parameter or a guard; ghost parameters \
                          are supported only on a single clause of named parameters."
            param_name.txt)
     | None -> ());
    (* General path: synthesise fresh arg names based on first clause's arity.

       Except when the FIRST clause dominates — no guard, every parameter a
       plain variable — in which case every call goes to it, the later heads
       are unreachable, and its declared parameter types (a refinement in
       particular) ARE the function's contract.  Keep its names and types on
       the merged clause then, so `fn f(n : {Int | n > 0}) do n end` followed
       by `fn f(0) do 0 end` still obliges `f(0 - 1)`; until 2026-09-13 the
       merge rebuilt every parameter untyped and the refinement was lost
       before the checker ever saw it (specs/todos/2026-09-03-desugar-dropped-…).
       Keeping the user's own names, not fresh ones, is what keeps the
       predicate's `n` bound; capture in a later arm's body is impossible
       since that arm never runs.  Any other shape (a literal or guard in
       the first clause) keeps the types without their refinements: adopting
       a non-dominating head's refinement as the whole function's contract
       would reject a value another head legitimately handles. *)
    let first_dominates =
      first.fc_guard = None
      && List.for_all
           (function FPNamed _ | FPDefault _ | FPPat (PatVar _) -> true | FPPat _ -> false)
           first.fc_params
    in
    let arity = List.length first.fc_params in
    let arg_names =
      if first_dominates then
        List.map
          (function
            | FPNamed p | FPDefault (p, _) -> p.param_name
            | FPPat (PatVar n) -> n
            | FPPat _ -> assert false)
          first.fc_params
      else List.init arity fresh_arg_name
    in
    let merged_param i name =
      if first_dominates then
        match List.nth first.fc_params i with
        | FPNamed p | FPDefault (p, _) -> FPNamed { p with param_name = name }
        | FPPat _ -> mk_named_param name
      else
        let ty, others = merged_param_ty clauses i in
        (* If a head says otherwise, an error names this parameter: point at
           the annotation it has. *)
        let param_name =
          match ty with
          | Some t when others <> [] -> { name with span = ty_span ~default:name.span t }
          | _ -> name in
        FPNamed { param_name; param_ty = ty; param_lin = Unrestricted }
    in
    (* A head's annotation that reads differently from the merged one is
       checked where the argument is matched. *)
    let scrutinee_arg i name =
      if first_dominates then EVar name
      else
        List.fold_left (fun e t ->
            let sp = ty_span ~default:fn_span t in
            (* The argument's own span is generated: an error there is not shown. *)
            let e = match e with EVar n -> EVar { n with span = sp } | e -> e in
            EAnnot (e, t, sp)) (EVar name) (snd (merged_param_ty clauses i))
    in

    (* Build the scrutinee expression from the generated arg names. *)
    let scrutinee : expr =
      match arg_names with
      | [n] -> scrutinee_arg 0 n
      | ns  -> ETuple (List.mapi scrutinee_arg ns, fn_span)
    in

    (* Convert one clause into a match branch. *)
    let clause_to_branch (clause : fn_clause) : branch =
      let patterns = List.map fn_param_to_pattern clause.fc_params in
      let pat : pattern =
        match patterns with
        | [p] -> p
        | ps  -> PatTuple (ps, clause.fc_span)
      in
      with_conn_scope (params_bind_conn clause.fc_params) (fun () ->
        { branch_pat   = pat
        ; branch_guard = Option.map desugar_expr clause.fc_guard
        ; branch_body  = desugar_expr clause.fc_body
        })
    in

    let branches = List.map clause_to_branch clauses in

    (* Build the merged body: match (arg0, …, argN) do … end *)
    let body = EMatch (scrutinee, branches, fn_span) in

    (* Single merged clause with all FPNamed params *)
    let merged_clause : fn_clause =
      { fc_params = List.mapi merged_param arg_names
      ; fc_guard  = None
      ; fc_body   = body
      ; fc_span   = fn_span
      ; fc_params_span = fn_span
      }
    in
    { def with fn_clauses = [merged_clause] }

(* ---- Declaration desugaring ---- *)

let rec desugar_decl (d : decl) : decl =
  match d with
  | DFn (def, sp) ->
    DFn (desugar_fn_def def sp, sp)

  | DLet (vis, b, sp) ->
    DLet (vis, { b with bind_expr = desugar_expr b.bind_expr
                       ; bind_ty  = Option.map desugar_ty b.bind_ty }, sp)

  | DType (vis, name, tparams, td, sp) ->
    (* Field/variant-arg types can themselves carry `TyRefine` predicates
       (`type T = { x : {Int | x > 0} }`) — flatten qualified spellings
       there the same way fn signatures are handled above. *)
    let td' = match td with
      | TDAlias (t, vs) -> TDAlias (desugar_ty t, vs)
      | TDVariant vs -> TDVariant (List.map (fun v -> { v with var_args = List.map desugar_ty v.var_args }) vs)
      | TDRecord fs  -> TDRecord (List.map (fun f -> { f with fld_ty = desugar_ty f.fld_ty }) fs)
    in
    DType (vis, name, tparams, td', sp)

  | DActor (vis, name, actor, sp) ->
    let init'     = desugar_expr actor.actor_init in
    (* Parameter and state types, like a function's ([desugar_ty]): a
       refinement alias in a message or the state expands here. *)
    let param (p : param) = { p with param_ty = Option.map desugar_ty p.param_ty } in
    let handlers' = List.map (fun h ->
        { h with ah_body = desugar_expr h.ah_body; ah_params = List.map param h.ah_params;
                 ah_ensures = Option.map desugar_expr h.ah_ensures })
        actor.actor_handlers in
    let actor = { actor with
                  actor_state = List.map (fun f -> { f with fld_ty = desugar_ty f.fld_ty }) actor.actor_state;
                  actor_init_params = List.map param actor.actor_init_params } in
    (* A supervised child's `init` arguments (D24) are expressions too. *)
    let sup' = Option.map (fun sc ->
        { sc with sc_fields = List.map (fun sf ->
              { sf with sf_init_args = List.map desugar_expr sf.sf_init_args })
              sc.sc_fields }) actor.actor_supervise in
    let on_stop' = Option.map (fun h ->
        { h with ah_body = desugar_expr h.ah_body }) actor.actor_on_stop in
    DActor (vis, name, { actor with actor_init = init'; actor_handlers = handlers';
                                    actor_invariant = Option.map desugar_expr actor.actor_invariant;
                                    actor_supervise = sup'; actor_on_stop = on_stop' }, sp)

  | DMod (name, vis, decls, sp) ->
    let decls', once = with_dl_hoist (fun () -> List.map desugar_decl decls) in
    DMod (name, vis, decls' @ once, sp)

  | DInterface (idef, sp) ->
    (* Desugar default method bodies *)
    let methods' = List.map (fun (m : method_decl) ->
        { m with md_default = Option.map desugar_expr m.md_default }
      ) idef.iface_methods in
    DInterface ({ idef with iface_methods = methods' }, sp)

  | DImpl (idef, sp) ->
    (* Desugar each provided method's fn_def *)
    let methods' = List.map (fun (name, def) ->
        (* `scoped` on an impl method's parameter is not checked (a call
           reaches the method through the interface, whose signature cannot
           carry it), so it stays in the type and the typechecker reports it. *)
        (name, desugar_fn_def ~scoped_ok:false def sp)
      ) idef.impl_methods in
    DImpl ({ idef with impl_methods = methods' }, sp)

  | DProtocol _ | DSig _ | DExtern _ | DUse _ | DAlias _ | DNeeds _ | DProofCap _
  | DAlwaysLinearType _ | DTransitions _ | DOpts _ ->
    d

  | DDeriving _ ->
    (* DDeriving is expanded by desugar_module before desugar_decl is called *)
    d

  | DSatisfy _ ->
    (* DSatisfy is expanded by desugar_module before desugar_decl is called *)
    d

  | DTest (tdef, sp) ->
    DTest ({ tdef with test_body = desugar_expr tdef.test_body }, sp)

  | DDescribe (name, decls, sp) ->
    DDescribe (name, List.map desugar_decl decls, sp)

  | DSetup (body, sp) ->
    DSetup (desugar_expr body, sp)

  | DSetupAll (body, sp) ->
    DSetupAll (desugar_expr body, sp)

  | DApp (adef, sp) ->
    (* Desugar: DApp → private __app_init__ function that returns a record
       { spec, on_start, on_stop }.  The interpreter detects __app_init__ in
       the environment and uses it to drive the supervisor lifecycle. *)
    let body' = desugar_expr adef.app_body in
    let on_start' = Option.map desugar_expr adef.app_on_start in
    let on_stop'  = Option.map desugar_expr adef.app_on_stop  in
    (* Build: fn __app_init__() -> { spec = <body>, on_start = <fn>, on_stop = <fn> } *)
    let none_val = ECon ({ txt = "None"; span = sp }, [], sp) in
    let wrap_opt = function
      | None   -> none_val
      | Some e -> ECon ({ txt = "Some"; span = sp }, [ELam ([], e, sp)], sp)
    in
    (* Annotate the spec field so the type checker verifies the body
       returns SupervisorSpec, rather than silently accepting any type. *)
    let spec_ty = TyCon ({ txt = "SupervisorSpec"; span = sp }, []) in
    let annotated_body = EAnnot (body', spec_ty, sp) in
    let result_expr = ERecord (
      [ ({ txt = "spec";     span = sp }, annotated_body)
      ; ({ txt = "on_start"; span = sp }, wrap_opt on_start')
      ; ({ txt = "on_stop";  span = sp }, wrap_opt on_stop')
      ], sp) in
    let init_fn : fn_def = {
      fn_name    = { txt = "__app_init__"; span = sp };
      fn_vis     = Private;
      fn_doc     = None;
      fn_attrs   = [];
      fn_ret_ty  = None;
      fn_bounds  = []; fn_attr_args = []; fn_needs = None;
      fn_clauses = [{
        fc_params = [];
        fc_guard  = None;
        fc_body   = result_expr;
        fc_span   = sp;
        fc_params_span = sp;
      }];
    } in
    DFn (init_fn, sp)

(* ---- Module entry point ---- *)

(** Collect interface definitions from a declaration list (one level deep). *)
let collect_interfaces (decls : decl list) : (string * interface_def) list =
  List.filter_map (function
    | DInterface (idef, _) -> Some (idef.iface_name.txt, idef)
    | _ -> None
  ) decls

(** Inject default methods from the interface into an impl that omits them. *)
let inject_defaults (interfaces : (string * interface_def) list) (d : decl) : decl =
  match d with
  | DImpl (idef, sp) ->
    (match List.assoc_opt idef.impl_iface.txt interfaces with
     | None -> d
     | Some iface ->
       let provided_names = List.map (fun (n, _) -> n.txt) idef.impl_methods in
       let extra_methods = List.filter_map (fun (m : method_decl) ->
           if List.mem m.md_name.txt provided_names then None
           else match m.md_default with
             | None -> None
             | Some default_expr ->
               (* Synthesise a fn_def for the default method.  The default body
                  has the method's FULL arrow type (`a -> a -> Bool`), so it is
                  almost always a lambda `fn x y -> ...`.  FLATTEN that lambda's
                  parameters into the synthesised fn's OWN parameters, rather
                  than wrapping it in a zero-param clause that merely RETURNS the
                  lambda.  Otherwise the call `neqx(a, b)` compiles to a 2-arg
                  call of a 0-param function: the args are dropped, the returned
                  closure is never applied, and its pointer is used as the result
                  — so the method always yields the same answer regardless of its
                  arguments (item 283; the interpreter applied the closure and
                  so was correct).  A non-lambda default (a bare value method)
                  keeps the zero-param clause. *)
               let desugared = desugar_expr default_expr in
               (* A default of function type whose body is NOT a lambda (a
                  `match` or `if` that picks one, say) used to keep the
                  zero-param clause too, so compiled code called a 0-param
                  function with the method's arguments and used the closure it
                  returned as the result: a crash.  Give the synthesised fn the
                  method's parameters and apply the body's value to them.  The
                  body then runs on each call, in both backends.  The arity is
                  that of the lambda the body ends in, else the number of
                  arrows in the method's type. *)
               let rec tail_lambda_arity (e : expr) =
                 match e with
                 | ELam (ps, _, _) -> Some (List.length ps)
                 | EMatch (_, b :: _, _) -> tail_lambda_arity b.branch_body
                 | EIf (_, t, _, _) -> tail_lambda_arity t
                 | EBlock (es, _) when es <> [] ->
                   tail_lambda_arity (List.nth es (List.length es - 1))
                 | EAnnot (e, _, _) -> tail_lambda_arity e
                 | _ -> None
               in
               let rec arrow_count (t : ty) =
                 match t with TyArrow (_, r) -> 1 + arrow_count r | _ -> 0 in
               let clause_params, clause_body =
                 match desugared with
                 | ELam (ps, body, _) -> List.map (fun p -> FPNamed p) ps, body
                 | other ->
                   let arity = match arrow_count m.md_ty with
                     | 0 -> 0
                     | n -> Option.value (tail_lambda_arity other) ~default:n in
                   if arity = 0 then [], other
                   else begin
                     let sp = m.md_name.span in
                     let names = List.init arity (fun i ->
                         { txt = Printf.sprintf "$dflt%d" i; span = sp }) in
                     ( List.map (fun n ->
                           FPNamed { param_name = n; param_ty = None;
                                     param_lin = Unrestricted }) names,
                       EApp (other, List.map (fun n -> EVar n) names, sp) )
                   end
               in
               let fn_def : fn_def = {
                 fn_name = m.md_name;
                 fn_vis = Private;
                 fn_doc = None;
                 fn_attrs = [];
                 fn_ret_ty = None;
                 fn_clauses = [{
                   fc_params = clause_params;
                   fc_guard = None;
                   fc_body = clause_body;
                   fc_span = m.md_name.span;
                   fc_params_span = m.md_name.span;
                 }];
                 fn_bounds = []; fn_attr_args = []; fn_needs = None;
               } in
               Some (m.md_name, fn_def)
         ) iface.iface_methods
       in
       if extra_methods = [] then d
       else DImpl ({ idef with impl_methods = idef.impl_methods @ extra_methods }, sp))
  | _ -> d

(** The whole program, after each file was desugared alone: an impl of an
    interface declared in another file gets that interface's defaults (which
    [inject_defaults] could not see in the impl's own file), then
    [Interface_laws.expand_program].  [context] is the other files'
    declarations when the caller keeps them apart (the LSP). *)
let link_program ?(context : decl list = []) (decls : decl list) : decl list =
  let rec ifaces ds =
    List.concat_map
      (function
        | DInterface (idef, _) -> [ (idef.iface_name.txt, idef) ]
        | DMod (_, _, inner, _) -> ifaces inner
        | _ -> [])
      ds
  in
  let all = ifaces (context @ decls) in
  let bare s = match String.rindex_opt s '.' with Some i -> String.sub s (i + 1) (String.length s - i - 1) | None -> s in
  let rec go ds =
    List.map
      (function
        | DImpl (idef, sp) ->
          (* By the interface's bare name: `impl Alg.Sem(..)` and a `use`d
             `impl Sem(..)` both find `Sem`. *)
          inject_defaults (List.map (fun (n, i) -> (bare n, i)) all)
            (DImpl ({ idef with impl_iface = { idef.impl_iface with txt = bare idef.impl_iface.txt } }, sp))
          |> (function
              | DImpl (idef', sp) -> DImpl ({ idef' with impl_iface = idef.impl_iface }, sp)
              | d -> d)
        | DMod (n, v, inner, sp) -> DMod (n, v, go inner, sp)
        | d -> d)
      ds
  in
  let decls = if all = [] then decls else go decls in
  Interface_laws.expand_program ~context decls

(* ── Derive expansion (moved to [Desugar_derive]) ─────────────────────────
   The band that lived here — [collect_type_defs] through [expand_satisfy],
   including [derive_impl] and the span-uniquification machinery — moved
   VERBATIM into [Desugar_derive].  It was self-contained in both directions:
   it referenced nothing defined elsewhere in this file and nothing below it,
   so it needed no forward-ref hook.  The six names the rest of this pass (and
   [desugar.mli]) still use are re-exported here, so no call site changed. *)
let mk_name = Desugar_derive.mk_name
let respan_ty = Desugar_derive.respan_ty
let collect_type_defs = Desugar_derive.collect_type_defs
let collect_fns = Desugar_derive.collect_fns
let expand_derive = Desugar_derive.expand_derive
let expand_satisfy = Desugar_derive.expand_satisfy

(** Check mutual exclusivity of [main] and [app] declarations.
    Reports a proper error with span if both are present. *)
let check_app_main_exclusivity (errors : Err.ctx) (decls : decl list) : unit =
  let main_span = List.find_map (function
      | DFn (def, sp) when def.fn_name.txt = "main" -> Some sp
      | _ -> None) decls in
  let app_span = List.find_map (function
      | DApp (_, sp) -> Some sp
      | _ -> None) decls in
  match main_span, app_span with
  | Some ms, Some as_ ->
    Err.error ~code:Err.Code.main_and_app errors ~span:ms
      (Printf.sprintf
         "A module cannot define both `main()` and an `app` declaration.\n\
          `main()` is for programs that run once and exit.\n\
          `app` is for long-running supervised applications with a process tree.\n\
          Choose one: `main()` at %s:%d, or `app` at %s:%d."
         ms.file ms.start_line as_.file as_.start_line)
  | _ -> ()

(** Check that [main], if present, has a valid entry-point signature: zero
    parameters.  A program asks for its authority with a [needs] clause.
    Parameters that are all [Cap(K)] are the form ocap phase 7b retired
    (deprecated in 0.8, removed after it); [Typecheck_retire] reports those
    with a fix, so this check leaves them to it.  Any other parameter list
    is rejected here with a clear diagnostic rather than left to silently
    misbehave downstream: the interpreter calls every [main] with
    zero arguments regardless of its declared arity, so a 1-parameter [main]
    that slips past this check becomes a partial application that is
    evaluated but never invoked (silent no-op, no error, no output); the
    native/WASI backend's runtime trampoline ([march_spawn_main]) invokes the
    compiled entry point through a bare 0-argument function pointer, so a
    mismatched-arity [main] there is an ABI-level miscompile (observed as a
    SIGBUS). *)
let check_main_signature (errors : Err.ctx) (decls : decl list) : unit =
  let is_cap_io_ty = function
    | Some (TyCon (n, [ TyCon (inner, []) ])) ->
      (* Any authority kind: the IO lattice, and since ocap phase 7 the
         root kinds outside it ([Actor.Introspect], [Actor.Debug]). *)
      n.txt = "Cap"
      && (inner.txt = "IO" || March_caps.Cap_lattice.is_authority inner.txt)
    | _ -> false
  in
  List.iter (function
      | DFn (def, _) when def.fn_name.txt = "main" ->
        (match def.fn_clauses with
         | [] -> ()
         | clause :: _ ->
           (* All-`Cap` parameters: the retired request form, reported
              with its fix by [Typecheck_retire]. *)
           let cap_param = function
             | FPNamed p | FPDefault (p, _) -> is_cap_io_ty p.param_ty
             | FPPat _ -> false
           in
           match clause.fc_params with
           | [] -> ()
           | params when List.for_all cap_param params -> ()
           | params ->
             let n = List.length params in
             let n_caps = List.length (List.filter cap_param params) in
             Err.error ~code:Err.Code.main_signature errors ~span:clause.fc_span
               (Printf.sprintf
                  "`main` must take no arguments: it asks for the program's authority with a `needs` clause, and the runtime passes it nothing.\n\
                   Found %d parameter%s, %d of which %s a capability.\n\
                   help: use `fn main() : () needs IO.Console, IO.Spawn do ... end` to request exactly what the program needs."
                  n (if n = 1 then "" else "s")
                  (n - n_caps) (if n - n_caps = 1 then "is not" else "are not")))
      | _ -> ()
    ) decls

(* ── Island bridge auto-generation ─────────────────────────────────────── *)

(** Check if the original declarations include [DDeriving(type_name, ...Json...)]
    for a given type name. *)
let has_json_derive (type_name_str : string) (decls : decl list) : bool =
  List.exists (function
    | DDeriving (tn, ifaces, _) ->
      tn.txt = type_name_str &&
      List.exists (fun (i : name) -> i.txt = "Json") ifaces
    | _ -> false
  ) decls

(** Check if a DFn with the given name exists in the declaration list. *)
let has_fn_named (fn_name_str : string) (decls : decl list) : bool =
  List.exists (function
    | DFn (def, _) -> def.fn_name.txt = fn_name_str
    | _ -> false
  ) decls

(** Generate [update_json] and [render_json] bridge functions for an island
    module that has State and Msg types with [derive Json], plus [update]
    and [render] functions.

    The generated code uses the polymorphic [from_json]/[to_json] builtins
    which dispatch via impl_tbl at runtime.  Because the generated call sites
    feed their results into [update(state, msg)], the typechecker infers the
    correct concrete types for each [from_json] call. *)
let gen_island_bridges (sp : span) : decl list =
  let v s = EVar { txt = s; span = sp } in
  let app f args = EApp (v f, args, sp) in
  let pat_var s = PatVar (mk_name s) in
  let pat_con c args = PatCon (mk_name c, args) in
  let wild = PatWild sp in
  let br pat body = { branch_pat = pat; branch_guard = None; branch_body = body } in
  let mk_pub_fn name params body : fn_def =
    { fn_name   = mk_name name;
      fn_vis    = Public;
      fn_doc    = None;
      fn_attrs  = [];
      fn_ret_ty = None;
      fn_bounds = []; fn_attr_args = []; fn_needs = None;
      fn_clauses = [{
        fc_params = List.map (fun p ->
          FPNamed { param_name = mk_name p; param_ty = None; param_lin = Unrestricted }
        ) params;
        fc_guard  = None;
        fc_body   = body;
        fc_span   = sp;
        fc_params_span = sp;
      }] }
  in
  (* update_json(state_json, msg_json) : String
       match (Json.parse(state_json), Json.parse(msg_json)) do
       (Ok(sjv), Ok(mjv)) ->
         match (from_json(sjv), from_json(mjv)) do
         (Ok(state), Ok(msg)) ->
           Json.to_string(to_json(update(state, msg)))
         _ -> state_json
         end
       _ -> state_json
       end *)
  let update_body =
    let outer_scrut = ETuple ([
      app "Json.parse" [v "state_json"];
      app "Json.parse" [v "msg_json"]
    ], sp) in
    let inner_scrut = ETuple ([
      app "from_json" [v "sjv"];
      app "from_json" [v "mjv"]
    ], sp) in
    let success =
      app "Json.to_string" [
        app "to_json" [
          app "update" [v "state"; v "msg"]
        ]
      ]
    in
    let inner_match = EMatch (inner_scrut, [
      br (PatTuple ([pat_con "Ok" [pat_var "state"];
                     pat_con "Ok" [pat_var "msg"]], sp)) success;
      br wild (v "state_json")
    ], sp) in
    EMatch (outer_scrut, [
      br (PatTuple ([pat_con "Ok" [pat_var "sjv"];
                     pat_con "Ok" [pat_var "mjv"]], sp)) inner_match;
      br wild (v "state_json")
    ], sp)
  in
  (* render_json(state_json) : String
       match Json.parse(state_json) do
       Ok(sjv) ->
         match from_json(sjv) do
         Ok(state) -> IOList.to_string(render(state))
         _ -> ""
         end
       _ -> ""
       end *)
  let render_body =
    let inner_match = EMatch (app "from_json" [v "sjv"], [
      br (pat_con "Ok" [pat_var "state"])
        (app "IOList.to_string" [app "render" [v "state"]]);
      br wild (ELit (LitString "", sp))
    ], sp) in
    EMatch (app "Json.parse" [v "state_json"], [
      br (pat_con "Ok" [pat_var "sjv"]) inner_match;
      br wild (ELit (LitString "", sp))
    ], sp)
  in
  let uf = mk_pub_fn "update_json" ["state_json"; "msg_json"] update_body in
  let rf = mk_pub_fn "render_json" ["state_json"] render_body in
  [DFn (uf, sp); DFn (rf, sp)]

(** If this module looks like an island (has State + Msg with derive Json,
    and update + render functions), inject auto-generated bridge functions
    so the user doesn't need to write them manually. *)
let maybe_inject_island_bridges
    (orig_decls : decl list) (expanded : decl list) : decl list =
  let is_island =
    has_json_derive "State" orig_decls &&
    has_json_derive "Msg" orig_decls &&
    has_fn_named "update" expanded &&
    has_fn_named "render" expanded
  in
  if is_island then begin
    (* Only inject if the user hasn't already written their own *)
    let already_has_update_json = has_fn_named "update_json" expanded in
    let already_has_render_json = has_fn_named "render_json" expanded in
    if already_has_update_json || already_has_render_json then expanded
    else
      let sp = match expanded with
        | DFn (_, sp) :: _ -> sp
        | _ -> dummy_span
      in
      (* Uniquify the generated spans, exactly as [Desugar_derive] does for
         derive-generated decls and for the same reason, which became a
         correctness requirement rather than a nicety once `from_json`
         dispatch became span-keyed (March_ast.Json_dispatch).
         [gen_island_bridges] stamps ONE span on every node it builds, so
         `update_json`'s two `from_json` calls — one decoding State, one
         decoding Msg — were indistinguishable to any span-keyed table: the
         second recording overwrote the first and both decoded as the same
         type, which is the shape of the original bug. *)
      expanded @ List.map Desugar_derive.respan_derived_decl (gen_island_bridges sp)
  end
  else expanded

(** Expand a [DFn] with [FPDefault] params into multiple [DFn] decls.
    Uses name mangling so each generated DFn has a unique name, making
    the output safe for the TIR/LLVM compiled pipeline.

    Example: [fn greet(name, greeting \\ "Hello") -> ...]
    Produces:
      [fn greet$2(name, greeting) -> ...]          (* full-arity, unique mangled name *)
      [fn greet$1(name) -> greet$2(name, "Hello")] (* short wrapper, calls mangled full *)
      [fn greet(name) -> greet$1(name)]            (* 1-arg dispatcher, original name *)
      [fn greet(name, greeting) -> greet$2(name, greeting)] (* 2-arg dispatcher *)

    The [greet$N] functions have unique names and are used by the TIR/LLVM pipeline.
    The [greet] dispatcher DFns (same original name, different arities) are combined
    into a VMultiarity value by the interpreter for backwards-compatible dispatch.
    The TIR lowering detects and skips the dispatcher DFns, rewriting call sites
    based on arity using the [greet$N] mangled names instead.
*)
let rec expand_defaults_decl (d : decl) : decl list =
  match d with
  | DFn (def, sp) ->
    (match def.fn_clauses with
     | [] -> [d]
     | first :: _ ->
       let params = first.fc_params in
       let required = List.filter (fun p -> match p with FPDefault _ -> false | _ -> true) params in
       let defaults = List.filter_map (fun p -> match p with FPDefault (param, e) -> Some (param, e) | _ -> None) params in
       if defaults = [] then [d]
       else begin
         let mk_var txt = EVar { txt; span = sp } in
         let n_total = List.length params in
         let full_mangled = Printf.sprintf "%s$%d" def.fn_name.txt n_total in
         (* Build the full-arity decl: replace FPDefault with FPNamed, rename to mangled name *)
         let strip_default = function
           | FPDefault (p, _) -> FPNamed p
           | other -> other
         in
         let full_params = List.map strip_default params in
         let full_clause = { first with fc_params = full_params } in
         let full_def = { def with fn_clauses = [full_clause];
                                   fn_name = { def.fn_name with txt = full_mangled } } in
         let full_decl = DFn (full_def, sp) in
         (* Helper: extract the arg name from a param for use at call sites *)
         let req_arg_of_param p =
           match p with
           | FPNamed p -> mk_var p.param_name.txt
           | FPPat (PatVar n) -> mk_var n.txt
           | FPDefault (p, _) -> mk_var p.param_name.txt
           | FPPat _ -> mk_var "__arg"   (* pattern params in required position: unusual *)
         in
         (* For i = 0 to n_defaults-1: generate a uniquely-named short-arity version.
            Each calls the full mangled version directly (no self-referential calls). *)
         let mangled_decls = List.init (List.length defaults) (fun i ->
           let this_arity = List.length required + i in
           let mangled_name = Printf.sprintf "%s$%d" def.fn_name.txt this_arity in
           let short_params =
             required @
             List.filteri (fun j _ -> j < i) (List.map (fun (p, _) -> FPNamed p) defaults)
           in
           (* Forward to the full-arity fn in its ORIGINAL parameter order: a
              default param is the caller's value for the first [i] defaults
              and its default expression after that.  (Appending all the
              required args first misplaced a required param declared AFTER a
              default one — `fn f(a, b \\ 1, k)` forwarded `f$3(a, k, 1)` — which
              only typechecked while the misplaced values happened to share a
              type.) *)
           let default_pos = ref 0 in
           let all_call_args = List.map (fun p ->
               match p with
               | FPDefault (dp, e) ->
                 let j = !default_pos in
                 incr default_pos;
                 if j < i then mk_var dp.param_name.txt else e
               | other -> req_arg_of_param other) params
           in
           (* Call the full mangled version, not the original name *)
           let body = EApp (mk_var full_mangled, all_call_args, sp) in
           let short_clause = { fc_params = short_params; fc_guard = None; fc_body = body; fc_span = sp; fc_params_span = sp } in
           let short_def = { def with fn_clauses = [short_clause]; fn_ret_ty = None;
                                      fn_name = { def.fn_name with txt = mangled_name } } in
           DFn (short_def, sp)
         ) in
         (* No dispatcher DFns: the interpreter (eval.ml) automatically creates
            VMultiarity entries for the base name by detecting foo$N patterns.
            The TIR pipeline rewrites call sites via _default_dispatch table. *)
         mangled_decls @ [full_decl]
       end)
  | DMod (name, vis, inner, sp) ->
    (* Recurse so a default-arg fn defined inside a NESTED module also gets its
       `foo$N` arity variants.  Without this the nested fn's `FPDefault` params
       reach [desugar_fn_def]'s strip-fast-path (added for the tuple-UAF fix)
       and lose their default VALUES entirely, so a reduced-arity call
       `Inner.foo(x)` fails.  Expansion runs before [desugar_decl], so the
       fast-path never sees the (now-expanded) fn.  Paired with the
       eval nested `foo$N`→base VMultiarity reconstruction so both backends
       agree. *)
    [DMod (name, vis, List.concat_map expand_defaults_decl inner, sp)]
  | _ -> [d]

(* ---- Intra-module qualification pass ---- *)

(** Collect the bare VALUE names declared directly in [decls].
    Does NOT recurse into nested [DMod].

    "Value name" means precisely: a name that can appear as an [EVar] and
    resolve to something this module declares.  That is the only currency both
    consumers deal in — [make_qualifier]/[qualify_level] rewrite [EVar]s, and
    [strip_entry_self_qual] renames [EVar]s (its [ECon] namespace is explicitly
    left alone).  So a declaration that introduces only a TYPE name, a
    CONSTRUCTOR name, a module/interface/protocol/signature name, or a
    capability name contributes NOTHING here even though it very much
    introduces a name — those live in namespaces neither consumer touches.

    The match below is deliberately EXHAUSTIVE over [Ast.decl] with no
    wildcard: this list decides which self-qualified spellings
    [strip_entry_self_qual] rewrites and which bare calls [qualify_level]
    qualifies, so a name added here silently changes which definition a call
    resolves to.  A new declaration form must therefore be classified
    explicitly rather than defaulting to "not a value name".

    [externs] splits the ONE case where the two consumers genuinely disagree,
    and the split is not cosmetic — getting it wrong miscompiles.  An extern
    `fn` IS a value name of the declaring module, so
    [strip_entry_self_qual] must know about it ([externs:true]).  But it is
    NOT emitted under a module-qualified name: codegen calls it by its C
    symbol (`labs`, or `<lib>_<fn>` by default), so [qualify_level] must NOT
    rewrite a bare intra-module call to it ([externs:false]).  Measured: with
    externs folded into the qualification set, a nested module calling its own
    extern bare compiled to `Undefined symbols: _Bar.my_abs`.

    Classification evidence (each verified by running a program that spells the
    name self-qualified, `Foo.thing` inside entry `mod Foo`, against the same
    program spelling it bare):
    - [DFn], [DLet] — the two original cases; bare value names.
    - [DExtern] — an extern block's [fn]s are ordinary lowercase value names,
      but only for the stripping consumer (see [externs] above).  Pre-fix,
      `Foo.labs(-3)` inside `mod Foo` failed with
      `unbound variable: Foo.labs` (interp) / `Undefined symbols: _Foo.labs`
      (compiled) while bare `labs(-3)` resolved.
    - [DInterface], [DImpl] — deliberately NOT included, and this is the one
      genuinely close call.  An interface method name IS lowercase and IS
      reachable as an [EVar], but it is not a MODULE-QUALIFIED name in March:
      it resolves through interface dispatch, not through module member
      lookup.  Verified — with the interface declared in a nested `mod Bar`,
      BOTH `Bar.greet(1)` written from outside AND the auto-qualified form
      [qualify_level] would produce fail identically, with
      `unbound variable: Bar.greet`.  So entry-level `Foo.greet(1)` failing is
      consistent with every other module, not a stripping gap.  Including
      these names actively regresses working code: [qualify_level] would
      rewrite the bare `greet(1)` inside a nested module that declares the
      interface into `Bar.greet(1)` (measured: a program that printed
      `hi-nested` started failing `unbound variable: Bar.greet`), and for
      [DImpl] it would additionally rewrite every bare `show(x)` in a module
      that merely implements `Show`, breaking dispatch to a method the
      implementing module does not own.  Making `Foo.greet` resolve would need
      interface methods to become qualifiable in general — a separate change,
      not a classification question.
    - [DActor] — the actor NAME is a constructor, not a value: `spawn(Counter)`
      parses as [ECon], and `spawn(Foo.Counter)` fails in the constructor
      namespace ("I don't know a constructor called `Foo.Counter`"), which
      [strip_entry_self_qual] documents as out of scope.  The functions
      lowering derives from an actor are underscore-mangled
      ([Counter_spawn]/[Counter_dispatch]/[Counter_Increment], confirmed via
      `MARCH_DUMP_TXT=tir-lower`) and are unwritable in source.
    - [DType], [DAlwaysLinearType] — a type name plus constructors, both
      uppercase and both in namespaces neither consumer rewrites.
    - [DDeriving], [DSatisfy] — already expanded into [DImpl] by
      [desugar_module] before either consumer runs; classified as [DImpl].
    - [DUse], [DAlias] — bring names in from ELSEWHERE.  Treating an imported
      name as one of ours would qualify it to a definition this module does
      not have.
    - [DMod] — a nested module name is uppercase (never an [EVar]), and
      [strip_entry_self_qual] already collects nested module names separately
      for its dotted-head guard.
    - [DDescribe] — its body admits only [test]/nested [describe] (see
      [describe_body] in parser.mly), so it can hold no value declaration.
    - [DProtocol], [DSig], [DInterface]'s own name, [DProofCap], [DApp],
      [DTransitions] — uppercase names in the type/module/capability
      namespaces.
    - [DNeeds], [DOpts], [DTest], [DSetup], [DSetupAll] — declare no name at
      all. *)
let collect_direct_names ~(externs : bool) (decls : decl list) : string list =
  List.concat_map (function
    | DFn (def, _) -> [def.fn_name.txt]
    | DLet (_, b, _) ->
      (* Exhaustive with NO wildcard, for the same reason the outer decl match
         is: this list decides which names [strip_entry_self_qual] rewrites and
         which bare calls [qualify_level] qualifies, so a pattern form silently
         dropped here makes `Mod.name` fail to resolve while bare `name` works.
         [add_pat_vars] below is the reference for the full constructor set. *)
      let rec from_pat = function
        | PatVar n -> [n.txt]
        | PatCon (_, ps) | PatTuple (ps, _) | PatAtom (_, ps, _) ->
          List.concat_map from_pat ps
        | PatRecord (fs, _) -> List.concat_map (fun (_, p) -> from_pat p) fs
        | PatAs (p, n, _) -> n.txt :: from_pat p
        (* An or-pattern binds the same names in every alternative, so the first
           alternative suffices; unioning all of them would be equivalent. *)
        | PatOr (ps, _) -> (match ps with [] -> [] | p :: _ -> from_pat p)
        | PatWild _ | PatLit _ -> []
      in
      from_pat b.bind_pat
    | DExtern (ext, _) ->
      if externs then List.map (fun ef -> ef.ef_name.txt) ext.ext_fns else []
    (* Names in namespaces neither consumer rewrites, names resolved by
       interface dispatch rather than module lookup, or no name at all. *)
    | DInterface _
    | DImpl _ | DActor _ | DType _ | DAlwaysLinearType _
    | DDeriving _ | DSatisfy _ | DUse _ | DAlias _ | DMod _
    | DDescribe _ | DProtocol _ | DSig _ | DProofCap _ | DApp _
    | DTransitions _ | DNeeds _ | DOpts _ | DTest _ | DSetup _
    | DSetupAll _ -> []
  ) decls

(** Extend [bound] with all variable names introduced by [pat]. *)
let rec add_pat_vars (bound : string list) (pat : pattern) : string list =
  match pat with
  | PatVar n -> n.txt :: bound
  | PatCon (_, ps) | PatTuple (ps, _) | PatAtom (_, ps, _) ->
    List.fold_left add_pat_vars bound ps
  | PatRecord (fs, _) ->
    List.fold_left (fun b (_, p) -> add_pat_vars b p) bound fs
  | PatAs (p, n, _) -> add_pat_vars (n.txt :: bound) p
  | PatOr (ps, _) -> List.fold_left add_pat_vars bound ps
  | PatWild _ | PatLit _ -> bound

(** Rewrite every variable reference of an expression: [go bound e] replaces
    [EVar n] by [EVar (rename bound n)], where [bound] holds the names bound
    locally at that point (parameters, [let]s, patterns, local fns). *)
let rename_vars (rename : string list -> name -> name) =
  let rec go bound e =
    match e with
    | EVar n -> EVar (rename bound n)
    | ELam (ps, body, sp) ->
      let bound' = List.fold_left (fun b p -> p.param_name.txt :: b) bound ps in
      ELam (ps, go bound' body, sp)
    | EBlock (es, sp) -> EBlock (go_block bound es, sp)
    | ELet (b, sp) ->
      (* RHS does not see its own binding; add_pat_vars is handled in go_block. *)
      ELet ({ b with bind_expr = go bound b.bind_expr }, sp)
    | ELetFn (nm, ps, ret, body, sp) ->
      (* The fn is bound in its own body: a recursive call is to itself. *)
      let bound' = List.fold_left (fun b p -> p.param_name.txt :: b) (nm.txt :: bound) ps in
      ELetFn (nm, ps, ret, go bound' body, sp)
    | ELetQ (pat, result, cont, sp) ->
      ELetQ (pat, go bound result, go (add_pat_vars bound pat) cont, sp)
    | ELetStar (pat, result, cont, sp) ->
      ELetStar (pat, go bound result, go (add_pat_vars bound pat) cont, sp)
    | EMatch (scrut, branches, sp) ->
      let branches' = List.map (fun br ->
          let bound' = add_pat_vars bound br.branch_pat in
          { br with branch_body  = go bound' br.branch_body
                 ; branch_guard = Option.map (go bound') br.branch_guard }
        ) branches in
      EMatch (go bound scrut, branches', sp)
    | EApp (f, args, sp)        -> EApp (go bound f, List.map (go bound) args, sp)
    | ECon (n, args, sp)        -> ECon (n, List.map (go bound) args, sp)
    | ETuple (es, sp)           -> ETuple (List.map (go bound) es, sp)
    | ERecord (fs, sp)          -> ERecord (List.map (fun (n, ex) -> (n, go bound ex)) fs, sp)
    | ERecordUpdate (b, fs, sp) ->
      ERecordUpdate (go bound b, List.map (fun (n, ex) -> (n, go bound ex)) fs, sp)
    | EField (ex, n, sp)        -> EField (go bound ex, n, sp)
    | EIf (c, t, f, sp)         -> EIf (go bound c, go bound t, go bound f, sp)
    | ERestrict (es, b, sp)     -> ERestrict (List.map (go bound) es, go bound b, sp)
    | EMock (es, h, b, sp)     -> EMock (List.map (go bound) es, go bound h, go bound b, sp)
    | ECond (arms, sp)          -> ECond (List.map (fun (c, b) -> (go bound c, go bound b)) arms, sp)
    | EPipe (l, r, sp)          -> EPipe (go bound l, go bound r, sp)
    | EAnnot (ex, ty, sp)       -> EAnnot (go bound ex, ty, sp)
    | EDbg (Some ex, sp)        -> EDbg (Some (go bound ex), sp)
    | ESend (cap, msg, sp)      -> ESend (go bound cap, go bound msg, sp)
    | ESpawn (ex, sp)           -> ESpawn (go bound ex, sp)
    | EAssert (ex, sp)          -> EAssert (go bound ex, sp)
    | EProof (PAssertBy (p, hints), sp) ->
      let hint_bound = match March_ast.Bounded_pred.forall_view p with
        | Some q -> q.binder.txt :: bound
        | None -> bound
      in
      EProof (PAssertBy (go bound p, List.map (go hint_bound) hints), sp)
    | EProof (pr, sp)           -> EProof (map_proof (go bound) pr, sp)
    | EAtom (a, args, sp)       -> EAtom (a, List.map (go bound) args, sp)
    | ESigil (s, ex, sp)        -> ESigil (s, go bound ex, sp)
    | ERefineMsg (ex, s, sp)        -> ERefineMsg (go bound ex, s, sp)
    | ELit _ | EHole _ | EResultRef _ | EDbg (None, _) -> e
  and go_block bound = function
    | [] -> []
    | ELet (b, sp) :: rest ->
      let b' = { b with bind_expr = go bound b.bind_expr } in
      ELet (b', sp) :: go_block (add_pat_vars bound b.bind_pat) rest
    | (ELetFn (nm, _, _, _, _) as e) :: rest ->
      go bound e :: go_block (nm.txt :: bound) rest
    | e :: rest -> go bound e :: go_block bound rest
  in
  go

(** Return the expression walker for [prefix]/[own_names].
    [go bound e] rewrites [EVar "name"] → [EVar "prefix.name"]
    when [name ∈ own_names] and [name ∉ bound]. *)
let make_qualifier (prefix : string) (own_names : string list) =
  let is_own n = List.mem n own_names && not (String.contains n '.') in
  rename_vars (fun bound n ->
      if is_own n.txt && not (List.mem n.txt bound)
      then { n with txt = prefix ^ n.txt } else n)

(** The names a clause's parameters bind. *)
let param_bound (fps : fn_param list) : string list =
  List.fold_left (fun acc fp -> match fp with
    | FPNamed p | FPDefault (p, _) -> p.param_name.txt :: acc
    | FPPat p -> add_pat_vars acc p) [] fps

(** Qualify bare intra-module calls in [DFn]/[DLet]/[DActor] at the current
    level.  Does NOT descend into nested [DMod] — those are handled by
    [qualify_module_refs]'s recursive walk. *)
let qualify_level (prefix : string) (own_names : string list) (decls : decl list) : decl list =
  let go = make_qualifier prefix own_names in
  List.map (function
    | DFn (def, sp) ->
      let def' = { def with fn_clauses = List.map (fun c ->
          let bound = param_bound c.fc_params in
          { c with fc_body  = go bound c.fc_body
                 ; fc_guard = Option.map (go bound) c.fc_guard }
        ) def.fn_clauses } in
      DFn (def', sp)
    | DLet (vis, b, sp) ->
      DLet (vis, { b with bind_expr = go [] b.bind_expr }, sp)
    | DActor (vis, name, actor, sp) ->
      (* The init params (D24) are bound in the init expression and in the
         supervised children's init arguments, nowhere else. *)
      let init_bound = List.map (fun p -> p.param_name.txt) actor.actor_init_params in
      let actor' = { actor with
        actor_init     = go init_bound actor.actor_init
      ; actor_supervise = Option.map (fun sc ->
            { sc with sc_fields = List.map (fun sf ->
                  { sf with sf_init_args = List.map (go init_bound) sf.sf_init_args })
                  sc.sc_fields }) actor.actor_supervise
      ; actor_handlers = List.map (fun h ->
            let bound = List.map (fun p -> p.param_name.txt) h.ah_params in
            { h with ah_body = go bound h.ah_body;
                     (* `state`, `old` and the bare field names mean the
                        spec's own things in a guarantee, never a module fn. *)
                     ah_ensures =
                       Option.map
                         (go ("state" :: "old"
                              :: List.map (fun f -> f.fld_name.txt) actor.actor_state @ bound))
                         h.ah_ensures })
            actor.actor_handlers
      ; actor_on_stop = Option.map (fun h ->
            { h with ah_body = go [] h.ah_body }) actor.actor_on_stop
      } in
      DActor (vis, name, actor', sp)
    | d -> d
  ) decls

(** Qualify bare intra-module function calls throughout the declaration tree.
    For each [DMod], rewrites [EVar "name"] → [EVar "Mod.name"] in function
    bodies when [name] is a function declared directly in that module.
    The prefix accumulates as the walk descends into nested modules so that
    "MyNet" inside the top-level module gets prefix "MyNet." matching TIR.

    [entry_prefix] seeds the accumulation for [decls] itself: "" for the
    entry file (TIR unwraps its own top-level mod, so its own name must NOT
    be part of the prefix — see [Typecheck.cap_qual_prefix]'s doc comment
    for the matching convention on the typecheck side), or
    ["ModName."] for a non-entry file loaded by its own top-level module
    name (e.g. a stdlib/auto-discovered dependency file, whose [mod_decls]
    is already the UNWRAPPED body of its own [mod ModName do ... end] —
    the parser splits a file's sole top-level mod into [mod_name]/[mod_decls]
    fields on [module_], so [decls] here never contains a [DMod] node for
    the file's own name). Without this, a bare intra-module call two levels
    deep inside such a file (e.g. stdlib's [CRDT.PNCounter] calling its own
    sibling [map_inc] bare) got qualified as only "PNCounter.map_inc"
    instead of "CRDT.PNCounter.map_inc" — mismatching the fully-qualified
    name TIR lowering assigns the actual definition, which undefined-symbols
    at link time (the reference and the definition never converged). *)
let qualify_module_refs ?(entry_prefix = "") (decls : decl list) : decl list =
  let rec walk prefix decls =
    List.map (function
      | DMod (name, vis, inner, sp) ->
        let mod_prefix = prefix ^ name.txt ^ "." in
        (* [externs:false] — codegen calls an extern by its C symbol, never
           under a module-qualified name, so a bare intra-module call to one
           must be left alone.  See [collect_direct_names]'s [externs] doc. *)
        let own_names  = collect_direct_names ~externs:false inner in
        (* Recurse first so nested mods pick up their full prefix. *)
        let inner' = walk mod_prefix inner in
        (* Then qualify this module's own function bodies. *)
        DMod (name, vis, qualify_level mod_prefix own_names inner', sp)
      | d -> d
    ) decls
  in
  walk entry_prefix decls

(** Normalize hand-written references that self-qualify with the ENTRY
    module's OWN name. TIR unwraps the entry module (the parser splits a
    file's sole top-level [mod Foo do ... end] into [mod_name]/[mod_decls],
    and TIR emits those members WITHOUT the [Foo.] prefix — see
    [qualify_module_refs]'s doc comment / [entry_prefix = ""]). But a source
    reference that spells out its own module — [Foo.bar(x)] inside [mod Foo],
    or [Outer.Inner.wrapped(5)] inside entry [mod Outer] — keeps its leading
    own-name segment (a dotted [EVar] never matches [make_qualifier]'s bare
    [is_own] test), so the reference and the unwrapped definition never
    converge → "unbound variable" (interp) / "Undefined symbols" (compiled).

    This strips ONLY the single leading [mod_name ^ "."] segment from every
    [EVar], so [Foo.wrapped -> wrapped] and [Outer.Inner.wrapped ->
    Inner.wrapped] (the nested [Inner.] survives to match the nested
    definition's still-qualified emitted name). Constructor names ([ECon])
    live in a separate namespace and are left untouched. Applied only to the
    entry module, before [qualify_module_refs].

    The prefix stays when the bare name means something else where it is
    written: a local ([fn f(id) do Foo.id(id) end]), or a member or import of
    the nested module around it.  Stripping it there called the wrong
    definition.  Every later stage resolves the dotted name to the entry's
    public fn, as it does for a call from another file.  None of them knows
    the entry's private fns, [let]s and externs by a dotted name (the
    typechecker would take the bare one's type), so there the reference is
    an error, reported to [errors].

    GUARD (must-name-something-of-ours): [mod_name] is only a genuine
    self-qualification prefix when the segment right after it names
    something this entry module ITSELF declares — a direct fn/let member
    (bare form, e.g. [Foo.bar]) or a nested [DMod] (dotted form, e.g.
    [Outer.Inner.wrapped]). Without this check, a MULTI-FILE project whose
    entry module's name is also a PREFIX of an unrelated sibling top-level
    module's dotted name — e.g. entry [mod MyApp] alongside a sibling file
    declaring top-level [mod MyApp.Router do ... end] (the documented
    "one mod per file" multi-file convention, see specs/lang/modules.md) —
    had its fully-qualified [MyApp.Router.dispatch] silently mangled to
    [Router.dispatch], which resolves to nothing (`Unknown module
    \`Router\``): "Router" is not a member OF the entry module, it is a
    DIFFERENT top-level module that merely happens to share a name prefix.
    Checking only the immediate next segment (not the whole remainder)
    correctly leaves such a reference fully qualified while still stripping
    genuine self-references, including nested ones like
    [Outer.Inner.wrapped] whose next segment ("Inner") IS a nested DMod
    declared directly in the entry's own [decls]. *)
let strip_entry_self_qual ?errors ?(members_of : decl list option) (mod_name : string)
    (decls : decl list) : decl list =
  let prefix = mod_name ^ "." in
  let plen = String.length prefix in
  (* Whose members count as "ours": the decls being rewritten, or (the
     remote shell, whose input is a separate module typed against the
     program) the entry module's own decls. *)
  let owner = Option.value members_of ~default:decls in
  (* [externs:true] — an extern `fn` IS a member of the entry module, so a
     self-qualified `Foo.my_extern` must be stripped like any other member. *)
  let direct_names = collect_direct_names ~externs:true owner in
  let nested_mod_names =
    List.filter_map (function DMod (n, _, _, _) -> Some n.txt | _ -> None) owner
  in
  let names_something_of_ours (suffix : string) : bool =
    let head = match String.index_opt suffix '.' with
      | Some i -> String.sub suffix 0 i
      | None -> suffix
    in
    List.mem head direct_names || List.mem head nested_mod_names
  in
  (* What a later stage can find under its dotted name. *)
  let public_fns =
    List.filter_map (function
        | DFn (def, _) when def.fn_vis = Public -> Some def.fn_name.txt
        | _ -> None) owner in
  (* [hidden]: the names an enclosing nested module declares or imports. *)
  let rename hidden (bound : string list) (n : name) : name =
    let len = String.length n.txt in
    if len > plen && String.sub n.txt 0 plen = prefix then
      let suffix = String.sub n.txt plen (len - plen) in
      let head = match String.index_opt suffix '.' with
        | Some i -> String.sub suffix 0 i
        | None -> suffix in
      if not (names_something_of_ours suffix) then n
      else if not (List.mem head bound) && not (hidden head)
      then { n with txt = suffix }
      else begin
        if not (List.mem suffix public_fns) then
          Option.iter (fun ctx ->
              Err.error ~code:Err.Code.unknown_qualified_name ctx ~span:n.span
                (Printf.sprintf
                   "`%s` can't be used here, because another `%s` is in scope and hides it.\n\
                    Rename one of the two." n.txt head))
            errors;
        n
      end
    else n
  in
  (* What the bare name means inside a nested module: that module's own
     member, or one it imports, hides the entry's.  Whether a glob import
     brings the name in is not known here, so it counts only for a public fn,
     which every later stage resolves under its dotted name too. *)
  let hidden_in outer (inner : decl list) =
    let own = collect_direct_names ~externs:true inner
              @ List.concat_map (function
                  | DMod (n, _, _, _) -> [ n.txt ]
                  | DAlias (a, _) -> [ a.alias_name.txt ]
                  | DInterface (i, _) -> List.map (fun m -> m.md_name.txt) i.iface_methods
                  | _ -> []) inner in
    let imports = List.filter_map (function
        | DUse (u, _) -> Some u.use_sel | _ -> None) inner in
    let named ns h = List.exists (fun (n : name) -> n.txt = h) ns in
    fun h ->
      List.mem h own || outer h
      || List.exists (function
          | UseAll -> List.mem h public_fns
          | UseNames ns -> named ns h
          | UseExcept ns -> List.mem h public_fns && not (named ns h)
          | UseSingle -> false) imports
  in
  (* Exhaustive over [decl] — NO wildcard.  The `| d -> d` that used to close
     this match meant a self-qualified reference survived unstripped in every
     declaration form except `fn`, `let`, `actor` and `mod`: `OuterB.g(-9)`
     inside an `impl` method of the entry module `OuterB` stayed a dotted name
     that nothing downstream resolves to the plain `g`, so the refinement
     checker silently raised no obligation for it while the identical call in a
     sibling `fn` was reported.  A new declaration form must be a compile error
     here rather than another silent asymmetry. *)
  let rec strip_decls hidden decls =
    let go = rename_vars (rename hidden) in
    let rw = go [] in
    let rw_fn (def : fn_def) =
      { def with fn_clauses = List.map (fun c ->
          let bound = param_bound c.fc_params in
          { c with fc_body  = go bound c.fc_body
                 ; fc_guard = Option.map (go bound) c.fc_guard }) def.fn_clauses }
    in
    List.map (function
      | DFn (def, sp) -> DFn (rw_fn def, sp)
      | DLet (vis, b, sp) -> DLet (vis, { b with bind_expr = rw b.bind_expr }, sp)
      | DActor (vis, name, actor, sp) ->
        let of_params ps = List.map (fun p -> p.param_name.txt) ps in
        let fields = List.map (fun f -> f.fld_name.txt) actor.actor_state in
        let init_bound = of_params actor.actor_init_params in
        let actor' = { actor with
          actor_init      = go init_bound actor.actor_init
        ; actor_supervise = Option.map (fun sc ->
              { sc with sc_fields = List.map (fun sf ->
                    { sf with sf_init_args = List.map (go init_bound) sf.sf_init_args })
                    sc.sc_fields }) actor.actor_supervise
        ; actor_handlers  = List.map (fun h ->
              let bound = of_params h.ah_params in
              { h with ah_body = go bound h.ah_body
                     ; ah_ensures = Option.map (go ("state" :: "old" :: fields @ bound)) h.ah_ensures })
                              actor.actor_handlers
        ; actor_on_stop   = Option.map (fun h -> { h with ah_body = rw h.ah_body })
                              actor.actor_on_stop
        ; actor_invariant = Option.map (go ("state" :: "old" :: fields)) actor.actor_invariant } in
        DActor (vis, name, actor', sp)
      | DMod (name, vis, inner, sp) -> DMod (name, vis, strip_decls (hidden_in hidden inner) inner, sp)
      | DImpl (idf, sp) ->
        DImpl ({ idf with impl_methods =
                            List.map (fun (n, def) -> (n, rw_fn def)) idf.impl_methods }, sp)
      | DInterface (idf, sp) ->
        DInterface ({ idf with iface_methods =
                                 List.map (fun (m : method_decl) ->
                                     { m with md_default = Option.map rw m.md_default })
                                   idf.iface_methods }, sp)
      | DApp (app, sp) ->
        DApp ({ app with app_body     = rw app.app_body
                       ; app_on_start = Option.map rw app.app_on_start
                       ; app_on_stop  = Option.map rw app.app_on_stop }, sp)
      | DTest (t, sp) -> DTest ({ t with test_body = rw t.test_body }, sp)
      | DSetup (e, sp) -> DSetup (rw e, sp)
      | DSetupAll (e, sp) -> DSetupAll (rw e, sp)
      (* A `describe` block is part of its module's scope, so its decls are
         stripped against the SAME prefix — not re-derived like a nested mod. *)
      | DDescribe (name, ds, sp) -> DDescribe (name, strip_decls hidden ds, sp)
      (* ── Inert: no expression that can carry a self-qualified name. ────── *)
      | DType _ | DAlwaysLinearType _   (* type definitions: types only *)
      | DSig _                          (* signature: names and types only *)
      | DProtocol _                     (* session type: message types *)
      | DTransitions _                  (* state-machine edges: bare fn names *)
      | DExtern _                       (* FFI signatures; bodies live in C *)
      | DNeeds _ | DProofCap _ | DOpts _ (* capability paths / names / flags *)
      | DDeriving _ | DSatisfy _        (* expanded into DImpl later in desugar *)
      | DUse _ | DAlias _ as d -> d     (* import/alias paths, not references *)
    ) decls
  in
  strip_decls (fun _ -> false) decls

(** Expand the [DDeriving] and [DSatisfy] nodes of one declaration level into
    [DImpl]s (and default-argument variants, via [expand_defaults_decl]).

    Recurses into nested [DMod]s (2026-09-15): a `derive` inside a nested
    module used to reach the typechecker unexpanded, where the [DDeriving]
    arm silently returns the env -- so `derive Json for T` in `mod Inner`
    generated NOTHING, and the first `from_json` pinned to `T` failed at run
    time as "cannot determine type".  The typed remote send made the hole
    visible (its codec check fails closed).  A nested level resolves type
    names against its own declarations first, then the enclosing ones
    ([outer_type_defs]), the way a bare type reference in that module does. *)
let rec expand_level ~program_types ~raw_ifaces ~raw_fns errors
    outer_type_defs (decls : decl list) : decl list =
  let type_defs = collect_type_defs decls @ outer_type_defs in
  List.concat_map (fun d ->
      match d with
      | DDeriving (type_name, ifaces, sp) ->
        expand_derive ~program_types errors type_defs type_name ifaces sp
      | DSatisfy (iface_names, type_names, sp) ->
        expand_satisfy errors raw_ifaces raw_fns iface_names type_names sp
      | DMod (name, vis, inner, sp) ->
        (* [expand_defaults_decl]'s own [DMod] arm recurses for default-arg
           variants; going through it here keeps that, and adds the derive
           and satisfy expansion at every level. *)
        let outer = Desugar_derive.current_salt_scope () in
        let scope = if outer = "" then name.txt else outer ^ "." ^ name.txt in
        [DMod (name, vis, Desugar_derive.with_salt_scope scope
                 (fun () -> expand_level ~program_types ~raw_ifaces ~raw_fns
                     errors type_defs inner), sp)]
      | _ -> expand_defaults_decl d
    ) decls

(** Desugar one declaration typed at a REPL prompt.  Usually one declaration;
    a `derive` or `satisfy` line is the impls it expands to, as
    [desugar_module] expands it in a file (left unexpanded, the typechecker
    and evaluator skip it without a word).  [session] is what the prompt
    accepted before it, newest first and not desugared: the types a `derive`
    may name, the interfaces and functions a `satisfy` may.  A later
    declaration of a name hides an earlier one.  Expansion errors go to
    [errors]. *)
let desugar_prompt_decl ~errors ~(session : decl list) (d : decl) : decl list =
  match d with
  | DDeriving _ | DSatisfy _ | DMod _ ->
    expand_level ~program_types:[]
      ~raw_ifaces:(collect_interfaces session) ~raw_fns:(collect_fns session)
      errors (collect_type_defs session) [d]
    |> List.map desugar_decl
  | _ -> [desugar_decl d]

(** Desugar an entire module.  Returns a new [module_] with all multi-head
    fns and pipe expressions lowered to their core forms.
    Also injects default interface method bodies into impls that omit them.
    [DDeriving] nodes are expanded into [DImpl] blocks here.

    [is_entry] (default [true], matching every pre-existing caller's actual
    usage) controls whether [m.mod_name] itself is included when qualifying
    bare intra-module calls (see [qualify_module_refs]'s doc comment): the
    program's entry file must NOT have its own top-level mod name folded in
    (TIR unwraps it — its members are emitted bare), but a non-entry file
    loaded by name (a stdlib module or an auto-discovered dependency, via
    [Resolver]) must, since TIR keeps ITS OWN top-level mod name as part of
    every member's fully-qualified emitted name. *)
let desugar_module ?errors ?(is_entry = true) (m : module_) : module_ =
  (* Only route expression-level errors into the context when the CALLER
     supplied one (and therefore inspects it): reporting into a defaulted
     throwaway context would silently swallow the diagnostic and return
     wrong desugared code. Context-less callers get the loud positioned
     ParseError from [desugar_expr_error] instead. *)
  let caller_ctx = errors in
  let errors = match errors with Some c -> c | None -> Err.create () in
  let saved_ctx = !expr_err_ctx in
  expr_err_ctx := caller_ctx;
  Fun.protect ~finally:(fun () -> expr_err_ctx := saved_ctx) @@ fun () ->
  (* Generated code's synthetic spans are salted with the module they are
     generated in (Desugar_derive.decl_salt). *)
  Desugar_derive.reset_salt_counts ();
  March_ast.Refine_msg.begin_pass ();
  with_aliases m.mod_decls @@ fun () ->
  Desugar_derive.with_salt_scope m.mod_name.txt @@ fun () ->
  let saved_own_check = !own_check_module in
  own_check_module :=
    m.mod_name.txt = "Check"
    || List.exists (function DMod (n, _, _, _) -> n.txt = "Check" | _ -> false) m.mod_decls;
  Fun.protect ~finally:(fun () -> own_check_module := saved_own_check) @@ fun () ->
  (* A library's `main` is an ordinary function. *)
  if is_entry then begin
    check_app_main_exclusivity errors m.mod_decls;
    check_main_signature errors m.mod_decls
  end;
  (* `@[endpoints]` protocols expand into generated nested modules here, ahead
     of everything else, so the generated declarations are desugared and later
     typechecked exactly like hand-written ones.  See
     [Desugar_endpoints.expand]; a module with no such protocol gets [].

     They are inserted BEFORE the user's first ordinary declaration (after any
     leading `needs`/`use`/`alias` directives), not appended: the typechecker
     registers `always_linear` types in declaration order, so a user function
     checked before the generated module is declared would see its state
     types as ordinary -- reuse and abandon silently accepted.  Measured, not
     guessed: the same hand-written nested module placed after `main` loses
     the reuse check.

     A protocol in a NESTED module expands inside that module, next to it, the
     same way (2026-10-03): its generated modules are siblings of the
     protocol's other declarations, reached relatively from that module and by
     qualified name (`Outer.P_Msg`) from outside.  Before this only the file's
     top level was expanded, so a protocol in `mod Outer` generated nothing
     and every use of `P_A` was "Unknown module". *)
  let nested scope name = if scope = "" then name else scope ^ "." ^ name in
  let rec expand_endpoints (decls : decl list) : decl list =
    let scope = Desugar_derive.current_salt_scope () in
    let decls =
      List.map (function
          | DMod (nm, vis, ds, sp) ->
            DMod (nm, vis, Desugar_derive.with_salt_scope (nested scope nm.txt)
                    (fun () -> expand_endpoints ds), sp)
          | d -> d) decls
    in
    match Desugar_endpoints.expand errors decls with
    | [] -> decls
    | generated ->
      let is_directive = function
        | DNeeds _ | DUse _ | DAlias _ | DOpts _ -> true
        | _ -> false
      in
      let rec split acc = function
        | d :: rest when is_directive d -> split (d :: acc) rest
        | rest -> (List.rev acc, rest)
      in
      let (lead, rest) = split [] decls in
      lead @ generated @ rest
  in
  let m = { m with mod_decls = expand_endpoints m.mod_decls } in
  (* Same-named nested actors, and every standard-library actor, get
     distinct names before anything keys an actor by its bare name
     (Desugar_actor_names).  A user file with no nested collision is
     returned unchanged. *)
  let m = { m with mod_decls =
                     Desugar_actor_names.expand errors ~root:m.mod_name.txt
                       ~stdlib:(!Desugar_actor_names.is_stdlib_file
                                  m.mod_name.span.file)
                       m.mod_decls } in
  (* `@[remote]` actors get an `<Actor>_Remote` module right AFTER the actor
     (Desugar_remote): its dispatch names the actor's message constructors,
     which a nested module sees only once the actor is declared. *)
  let m = { m with mod_decls = Desugar_remote.expand errors m.mod_decls } in
  (* An actor whose state only gained fields since the deployed build gets
     the `<actor>_migrate_state` the user would have written
     (Desugar_migrate_derive).  Before the two passes below, which treat it
     as a written one.  Never in the stdlib: the baseline names user actors. *)
  let m =
    if !Desugar_actor_names.is_stdlib_file m.mod_name.span.file then m
    else { m with mod_decls = Desugar_migrate_derive.expand ~errors m.mod_decls } in
  (* Hot-reload `<actor>_migrate_msg` gets its C-ABI wrapper right after it
     (Desugar_migrate). *)
  let m = { m with mod_decls = Desugar_migrate.expand m.mod_decls } in
  (* A `--hot-reload` build's `<actor>_migrate_state` gets the live-data
     check the reload server runs before ACTIVATE (Desugar_migrate_check). *)
  let m = { m with mod_decls = Desugar_migrate_check.expand m.mod_decls } in
  (* `<actor>_rollback_state` beside `<actor>_migrate_state` gets the
     round-trip lemma (H5, Desugar_rollback); erased before anything runs. *)
  let m =
    if !Desugar_actor_names.is_stdlib_file m.mod_name.span.file then m
    else { m with mod_decls = Desugar_rollback.expand m.mod_decls } in
  (* A `@compat(simulation)` actor gets, per message, its deployed and current
     handlers as logic-only step functions and the simulation lemma between
     them (H3, Desugar_simulation); erased before anything runs. *)
  let m =
    if !Desugar_actor_names.is_stdlib_file m.mod_name.span.file then m
    else { m with mod_decls = Desugar_simulation.expand m.mod_decls } in
  (* Collect interfaces and fns for satisfy expansion. *)
  let raw_ifaces = collect_interfaces m.mod_decls in
  let raw_fns    = collect_fns m.mod_decls in
  (* Expand DDeriving and DSatisfy nodes ([expand_level]); desugar
     everything else. *)
  (* Every type name the program declares, at any depth (a stdlib file
     declares the handle wrappers themselves and exempts nothing). *)
  let program_types =
    if !Desugar_actor_names.is_stdlib_file m.mod_name.span.file then []
    else
      let rec go acc ds =
        List.fold_left (fun acc d ->
            match d with
            | DType (_, n, _, _, _) | DAlwaysLinearType (_, _, n, _, _, _) -> n.txt :: acc
            | DMod (_, _, inner, _) | DDescribe (_, inner, _) -> go acc inner
            | _ -> acc) acc ds in
      go [] m.mod_decls in
  let expanded =
    expand_level ~program_types ~raw_ifaces ~raw_fns errors [] m.mod_decls in
  (* Auto-generate island bridge functions if this is an island module. *)
  let expanded = maybe_inject_island_bridges m.mod_decls expanded in
  let interfaces = collect_interfaces expanded in
  dl_counter := 0;
  let decls, once = with_dl_hoist (fun () -> List.map (fun d ->
      inject_defaults interfaces (desugar_decl d)
    ) expanded) in
  (* After the module's own declarations: the check of a literal reads the
     relations declared in the module, wherever in it they stand. *)
  let decls = decls @ once in
  (* Interface laws: one lemma per impl, over copies of its methods. *)
  let decls = Interface_laws.expand decls in
  (* The entry file's own top-level mod name is unwrapped by TIR, so a
     source reference that self-qualifies with it (e.g. [Foo.bar] inside
     [mod Foo]) must have that leading segment stripped before qualification,
     or the reference never converges on the bare-emitted definition. *)
  let decls =
    if is_entry then strip_entry_self_qual ~errors m.mod_name.txt decls else decls in
  let entry_prefix = if is_entry then "" else m.mod_name.txt ^ "." in
  let decls = qualify_module_refs ~entry_prefix decls in
  (* A computed path in a module whose own `needs` scopes it is checked
     against that scope where it is used (ocap design §4). *)
  Desugar_mod_scope.rewrite_module ~is_entry { m with mod_decls = decls }
