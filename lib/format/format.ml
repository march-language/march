(** March source code formatter.

    Formats a March [module_] AST back to idiomatic, consistently-styled
    source text.  Rules (opinionated, gofmt-style):
      - 2-space indentation
      - 80-character soft line-width target
      - One blank line between top-level declarations, except that a run of
        imports, or a run of capability declarations, stays tight
      - Match arms each on their own line
      - Inline form when expression fits within 80 columns

    Comment preservation: comments are extracted from the original source text
    with their line numbers and re-inserted at declaration boundaries (above
    `mod`, between declarations, after the last one, after the module).  The
    AST has no comments, so a declaration with a comment inside it (in its
    body, or between its doc string and its `fn`) is copied from the source
    as written, re-indented, rather than re-printed.  The round-trip check
    ([verify_format]) refuses any output that loses or reorders a comment.
    Blank lines between statements of a block are kept. *)

open March_ast.Ast

(* ------------------------------------------------------------------ *)
(* Comment extraction                                                  *)
(* ------------------------------------------------------------------ *)

type comment = {
  com_line : int;     (** 1-based start line *)
  com_end_line : int; (** 1-based end line (a block comment can span lines) *)
  com_text : string;  (** raw comment text (including -- / {- -}) *)
}

(** What the formatter knows about each source line (1-based; index 0 is
    unused).  [lit_start.(l)]: line [l] begins inside a string literal or a
    block comment, so its leading whitespace is content, not indentation.
    [code.(l)]: some character of line [l] is code (a string literal counts).
    [com.(l)]: some part of line [l] is a comment. *)
type line_info = {
  lit_start : bool array;
  code      : bool array;
  com       : bool array;
}

(** [src] with every bare carriage return that the lexer counts as a line
    break written as a newline, so that splitting on ['\n'] gives the lexer's
    lines.  The lexer breaks a line at a bare ['\r'] in code, in a comment
    and in a triple-quoted string (where its value is a newline anyway); in a
    plain string it is a character, and stays.  A ["\r\n"] pair is one break
    already.  The result has the same length and parses to the same tree.

    [depth] and [triple] are the lexer's [interp_depth] and [interp_triple]:
    the braces open since the last `${`, and which kind of string to resume
    when they close. *)
let normalize_breaks src =
  if not (String.contains src '\r') then src
  else begin
    let n = String.length src in
    let b = Bytes.of_string src in
    let at i c = i < n && src.[i] = c in
    let quotes i = at i '"' && at (i + 1) '"' && at (i + 2) '"' in
    let break i =
      if src.[i] = '\r' && not (at (i + 1) '\n') then Bytes.set b i '\n' in
    let rec code i depth triple =
      if i < n then
        if quotes i then triple_string (i + 3) depth triple
        else if src.[i] = '"' then plain_string (i + 1) depth triple
        else if src.[i] = '-' && at (i + 1) '-' then line_comment (i + 2) depth triple
        else if src.[i] = '{' && at (i + 1) '-' then block_comment (i + 2) 1 depth triple
        else if src.[i] = '{' && depth > 0 then code (i + 1) (depth + 1) triple
        else if src.[i] = '}' && depth = 1 then
          (if triple then triple_string (i + 1) 0 triple
           else plain_string (i + 1) 0 triple)
        else if src.[i] = '}' && depth > 0 then code (i + 1) (depth - 1) triple
        else (break i; code (i + 1) depth triple)
    and line_comment i depth triple =
      if i < n then
        if src.[i] = '\n' || src.[i] = '\r' then code i depth triple
        else line_comment (i + 1) depth triple
    and block_comment i nest depth triple =
      if i < n then
        if src.[i] = '{' && at (i + 1) '-' then block_comment (i + 2) (nest + 1) depth triple
        else if src.[i] = '-' && at (i + 1) '}' then
          (if nest = 1 then code (i + 2) depth triple
           else block_comment (i + 2) (nest - 1) depth triple)
        else (break i; block_comment (i + 1) nest depth triple)
    (* A string with no `${` of its own leaves the depth around it alone. *)
    and plain_string i depth triple =
      if i < n then
        if src.[i] = '"' then code (i + 1) depth triple
        else if src.[i] = '\\' then plain_string (i + 2) depth triple
        else if src.[i] = '$' && at (i + 1) '{' then code (i + 2) 1 false
        else plain_string (i + 1) depth triple
    and triple_string i depth triple =
      if i < n then
        if quotes i then code (i + 3) depth triple
        else if src.[i] = '\\' && at (i + 1) '$' then triple_string (i + 2) depth triple
        else if src.[i] = '$' && at (i + 1) '{' then code (i + 2) 1 true
        else (break i; triple_string (i + 1) depth triple)
    in
    code 0 0 false;
    Bytes.to_string b
  end

(** Scan [src] for [-- line comments] and [{- block comments -}],
    returning them in order with their 1-based start line numbers, plus the
    per-line facts in {!line_info}.  String literals are skipped so that
    [--] inside a string is not mistaken for a comment. *)
let scan_source src =
  let n = String.length src in
  let nlines =
    1 + String.fold_left (fun k c -> if c = '\n' then k + 1 else k) 0 src in
  let info = {
    lit_start = Array.make (nlines + 2) false;
    code      = Array.make (nlines + 2) false;
    com       = Array.make (nlines + 2) false;
  } in
  let comments = ref [] in
  let i = ref 0 in
  let line = ref 1 in
  (* A newline seen while inside a literal or comment: the next line starts
     inside it. *)
  let newline_inside () = incr line; info.lit_start.(!line) <- true in
  while !i < n do
    let c = src.[!i] in
    if c = '"' then begin
      info.code.(!line) <- true;
      (* Skip over a string literal — handles backslash escapes. *)
      incr i;
      let in_triple =
        !i + 1 < n && src.[!i] = '"' && src.[!i+1] = '"'
      in
      if in_triple then begin
        (* Triple-quoted string: skip until closing triple-quote *)
        i := !i + 2;
        let stop = ref false in
        while !i < n && not !stop do
          if !i + 2 < n && src.[!i] = '"' && src.[!i+1] = '"' && src.[!i+2] = '"' then begin
            i := !i + 3; stop := true
          end else begin
            if src.[!i] = '\n' then (newline_inside (); info.code.(!line) <- true);
            incr i
          end
        done
      end else begin
        (* Regular string: skip until closing unescaped quote *)
        while !i < n && src.[!i] <> '"' do
          if src.[!i] = '\\' && !i + 1 < n then begin
            if src.[!i + 1] = '\n' then (newline_inside (); info.code.(!line) <- true);
            i := !i + 2
          end else begin
            if src.[!i] = '\n' then (newline_inside (); info.code.(!line) <- true);
            incr i
          end
        done;
        if !i < n then incr i (* skip closing quote *)
      end
    end else if c = '-' && !i + 1 < n && src.[!i+1] = '-' then begin
      let start_line = !line in
      info.com.(!line) <- true;
      let j = ref (!i + 2) in
      while !j < n && src.[!j] <> '\n' do incr j done;
      comments := { com_line = start_line; com_end_line = start_line;
                    com_text = String.sub src !i (!j - !i) } :: !comments;
      i := !j
    end else if c = '{' && !i + 1 < n && src.[!i+1] = '-' then begin
      let start_line = !line in
      info.com.(!line) <- true;
      let depth = ref 1 in
      let j = ref (!i + 2) in
      while !j < n && !depth > 0 do
        if !j + 1 < n && src.[!j] = '{' && src.[!j+1] = '-' then begin
          incr depth; j := !j + 2
        end else if !j + 1 < n && src.[!j] = '-' && src.[!j+1] = '}' then begin
          decr depth; j := !j + 2
        end else begin
          if src.[!j] = '\n' then (newline_inside (); info.com.(!line) <- true);
          incr j
        end
      done;
      comments := { com_line = start_line; com_end_line = !line;
                    com_text = String.sub src !i (!j - !i) } :: !comments;
      i := !j
    end else begin
      if c = '\n' then incr line
      else if c <> ' ' && c <> '\t' && c <> '\r' then info.code.(!line) <- true;
      incr i
    end
  done;
  (List.rev !comments, info)

let extract_comments src = fst (scan_source (normalize_breaks src))

(** The source lines and per-line facts of the module being formatted.  Read
    only (never advanced), so speculative rendering may consult them freely.
    Empty outside [format_module]. *)
let cur_lines : string array ref = ref [||]
let cur_info : line_info ref =
  ref { lit_start = [||]; code = [||]; com = [||] }

(** A [March_ast.Ast.span] block, recognised structurally: the only
    five-field record whose first field is a string and whose other four are
    immediate ints. *)
let is_span_obj o =
  Obj.is_block o && Obj.tag o = 0 && Obj.size o = 5
  && (let f0 = Obj.field o 0 in Obj.is_block f0 && Obj.tag f0 = Obj.string_tag)
  && Obj.is_int (Obj.field o 1) && Obj.is_int (Obj.field o 2)
  && Obj.is_int (Obj.field o 3) && Obj.is_int (Obj.field o 4)

(** Line [l] of the current source is empty or whitespace only, outside any
    literal or comment. *)
let src_blank l =
  let info = !cur_info in
  l >= 1 && l < Array.length info.code
  && not info.lit_start.(l) && not info.code.(l) && not info.com.(l)

(** Some line strictly between [a] and [b] is blank. *)
let blank_between a b =
  let rec go l = l < b && (src_blank l || go (l + 1)) in
  go (a + 1)

(* ------------------------------------------------------------------ *)
(* Formatting context                                                  *)
(* ------------------------------------------------------------------ *)

type ctx = {
  buf      : Buffer.t;
  mutable indent  : int;
  comments : comment array;
  mutable com_idx : int;
}

let make_ctx comments = {
  buf      = Buffer.create 4096;
  indent   = 0;
  comments = Array.of_list comments;
  com_idx  = 0;
}

let ind ctx    = String.make (ctx.indent * 2) ' '
let put ctx s  = Buffer.add_string ctx.buf s
let nl  ctx    = Buffer.add_char   ctx.buf '\n'

(** Emit [ind ctx ^ s ^ "\n"]. *)
let line ctx s =
  put ctx (ind ctx);
  put ctx s;
  nl ctx

(** Run [f()] with indentation increased by one level. *)
let indented ctx f =
  ctx.indent <- ctx.indent + 1;
  (try f () with e -> ctx.indent <- ctx.indent - 1; raise e);
  ctx.indent <- ctx.indent - 1

(** The output so far ends with an empty line (or is empty). *)
let ends_blank ctx =
  let n = Buffer.length ctx.buf in
  n = 0 || (n >= 2 && Buffer.nth ctx.buf (n - 1) = '\n' && Buffer.nth ctx.buf (n - 2) = '\n')

(** Emit comment [c] at the current indentation, keeping a blank source line
    before it (unless the output already ends with one) and after it (when
    [next_line], the line of whatever follows, is further down). *)
let emit_comment ctx c ~next_line =
  if src_blank (c.com_line - 1) && not (ends_blank ctx) then nl ctx;
  (* A multi-line block comment's continuation lines are content. *)
  (match String.index_opt c.com_text '\n' with
   | None -> line ctx c.com_text
   | Some _ -> put ctx (ind ctx); put ctx c.com_text; nl ctx);
  if c.com_end_line + 1 < next_line && src_blank (c.com_end_line + 1) then nl ctx

(** Flush all comments whose line number is strictly less than [node_line]
    (i.e. the comment appeared before the node starts). *)
let flush_comments_before ctx node_line =
  while ctx.com_idx < Array.length ctx.comments &&
        ctx.comments.(ctx.com_idx).com_line < node_line do
    let c = ctx.comments.(ctx.com_idx) in
    ctx.com_idx <- ctx.com_idx + 1;
    let next_line =
      if ctx.com_idx < Array.length ctx.comments
         && ctx.comments.(ctx.com_idx).com_line < node_line
      then ctx.comments.(ctx.com_idx).com_line
      else node_line
    in
    emit_comment ctx c ~next_line
  done

(* ------------------------------------------------------------------ *)
(* Literals                                                            *)
(* ------------------------------------------------------------------ *)

(* The March lexer's float literal only matches [digit+ '.' digit+] — it has
   no exponent form. OCaml's [string_of_float] switches to scientific
   notation (e.g. "9.537e-07") for small/large magnitudes, which the lexer
   then can't re-parse. Expand any scientific-notation output back into plain
   decimal digits by shifting the decimal point, so `--fmt` output is always
   re-parseable (idempotent). *)
let expand_scientific s =
  match String.index_opt s 'e' with
  | None -> s
  | Some ei ->
    let mantissa = String.sub s 0 ei in
    let exp = int_of_string (String.sub s (ei + 1) (String.length s - ei - 1)) in
    let neg, mantissa =
      if mantissa.[0] = '-' then true, String.sub mantissa 1 (String.length mantissa - 1)
      else false, mantissa
    in
    let int_part, frac_part =
      match String.index_opt mantissa '.' with
      | Some di -> String.sub mantissa 0 di, String.sub mantissa (di + 1) (String.length mantissa - di - 1)
      | None -> mantissa, ""
    in
    let digits = int_part ^ frac_part in
    let point_pos = String.length int_part + exp in
    let body =
      if point_pos <= 0 then
        "0." ^ String.make (-point_pos) '0' ^ digits
      else if point_pos >= String.length digits then
        digits ^ String.make (point_pos - String.length digits) '0' ^ ".0"
      else
        String.sub digits 0 point_pos ^ "." ^ String.sub digits point_pos (String.length digits - point_pos)
    in
    if neg then "-" ^ body else body

(* String literal escaping, matching the lexer's own escapes
   (lib/lexer/lexer.mll [read_string]).  OCaml's [String.escaped] is not that:
   it writes each UTF-8 byte as a decimal escape (\226) that the lexer
   rejects, and it leaves `${` alone, which then re-lexes as an
   interpolation. *)
let escape_string s =
  let b = Buffer.create (String.length s + 8) in
  let n = String.length s in
  String.iteri (fun i c ->
    match c with
    | '\\' -> Buffer.add_string b {|\\|}
    | '"' -> Buffer.add_string b {|\"|}
    | '\n' -> Buffer.add_string b {|\n|}
    | '\t' -> Buffer.add_string b {|\t|}
    | '\r' -> Buffer.add_string b {|\r|}
    | '\b' -> Buffer.add_string b {|\b|}
    | '\012' -> Buffer.add_string b {|\f|}
    | '\000' -> Buffer.add_string b {|\0|}
    | '$' when i + 1 < n && s.[i + 1] = '{' -> Buffer.add_string b {|\$|}
    | c when Char.code c < 0x20 || Char.code c = 0x7f ->
      Buffer.add_string b (Printf.sprintf {|\x%02x|} (Char.code c))
    | c -> Buffer.add_char b c) s;
  Buffer.contents b

(** [s] as an ordinary double-quoted March string literal. *)
let quote_string s = "\"" ^ escape_string s ^ "\""

let contains_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

(* A triple-quoted string has one escape (backslash-dollar), so its content
   is printed raw except for an interpolation opener.  Content holding three
   double quotes in a row or a literal backslash-dollar, or ending in a double
   quote, cannot be spelled that way and takes the ordinary escaped form; so
   does a carriage return, which the lexer folds into the newline after it. *)
let triple_safe s =
  not (contains_sub s {|"""|}) && not (contains_sub s {|\$|})
  && not (String.contains s '\r')
  && not (String.length s > 0 && s.[String.length s - 1] = '"')

let escape_triple s =
  let b = Buffer.create (String.length s + 8) in
  let n = String.length s in
  String.iteri (fun i c ->
    if c = '$' && i + 1 < n && s.[i + 1] = '{' then Buffer.add_string b {|\$|}
    else Buffer.add_char b c) s;
  Buffer.contents b

let fmt_lit = function
  | LitInt n    -> string_of_int n
  | LitFloat f when f = Float.infinity ->
    (* A literal too large for a Float, such as `2.0e400`, is infinity. *)
    "1.0e999"
  | LitFloat f  ->
    (* The shortest %g form that reads back as the same float.
       [string_of_float] keeps only 12 significant digits, so formatting
       used to change a literal's value (3.14159265358979 -> 3.14159265359). *)
    let s =
      let rec go p =
        let s = Printf.sprintf "%.*g" p f in
        if p >= 17 || float_of_string s = f then s else go (p + 1)
      in
      go 1
    in
    let s = if String.contains s 'e' then expand_scientific s else s in
    (* March requires digit+ '.' digit+ — ensure at least one digit after decimal *)
    if not (String.contains s '.') then s ^ ".0"
    else begin
      (* If the string ends with '.', append '0' *)
      if s.[String.length s - 1] = '.' then s ^ "0"
      else s
    end
  | LitString s ->
    (* Use triple quotes for multi-line strings that are actual content blocks,
       not short strings that just contain a \n *)
    if String.contains s '\n' && String.length s > 10 && triple_safe s then
      let triple = "\"\"\"" in
      triple ^ escape_triple s ^ triple
    else
      "\"" ^ escape_string s ^ "\""
  | LitBool b   -> if b then "true" else "false"
  | LitAtom s   -> ":" ^ s

(* ------------------------------------------------------------------ *)
(* Types                                                               *)
(* ------------------------------------------------------------------ *)

(* Forward reference to the inline expression formatter, used to render
   refinement predicates faithfully (so reformatting never drops the predicate).
   Assigned once [expr_inline] is in scope, at the bottom of this module. *)
let fmt_pred_ref : (expr -> string) ref =
  ref (fun _ -> invalid_arg "Format.fmt_pred_ref: used before initialisation")

(* The abstract-refinement DEFINER `D1 -> … -> Dn -> Bool[p]`, as the parser
   rewrites it (Parser.abstract_definer_arrow): each domain carries a binder
   (a synthetic `$x…` when the user wrote none), and the codomain is `{Bool |
   _ == p(x1, …, xn)}` over exactly those binders, MARKED with the binder `_`.
   Returns the domains and `p`.  An unmarked codomain is a user's spelled-out
   long form and is printed as written: printed as the shorthand under an
   outer arrow (`Int -> ({x : a | true}) -> {Bool | _ == p(x)}`) it would
   re-parse as a definer of two arguments.
   A capability set on the definer binds to its innermost arrow
   (Parser.attach_needs), so `k -> v -> Bool[p] needs c` is `k -> (v ->
   Bool[p] needs c)`: the walk steps through that one [TyNeeds] and returns
   the set, which prints after the shorthand and re-parses to the same tree. *)
let definer_chain (t : ty) : (ty list * string * needs_elem list option) option =
  let rec go ?needs doms t =
    match t with
    | TyNeeds ((TyArrow _ as a), es) when needs = None && doms <> [] -> go ~needs:es doms a
    | TyArrow (dom, cod) when needs = None -> go (dom :: doms) cod
    | TyArrow (dom, (TyRefine _ as cod)) -> go ?needs (dom :: doms) cod
    | TyRefine (TyCon ({ txt = "Bool"; _ }, []), m,
                EApp (EVar { txt = "=="; _ }, [ EVar { txt = "_"; _ }; EApp (EVar p, args, _) ], _)) ->
      let doms = List.rev doms in
      let marked = match m with Some { txt = "_"; _ } -> true | _ -> false in
      let binder d = match d with TyRefine (_, Some { txt; _ }, _) -> Some txt | _ -> None in
      let arg a = match a with EVar { txt; _ } -> Some txt | _ -> None in
      if doms <> [] && marked
         && List.length args = List.length doms
         && List.map binder doms = List.map arg args
      then Some (doms, p.txt, needs)
      else None
    | _ -> None
  in
  match t with TyArrow _ -> go [] t | _ -> None

(* A capability set inside a type (`String -> String needs IO.FileRead("/srv/")`).
   [Ast.show_needs] prints a scope's raw encoding (`IO.FileRead(/srv/)`),
   which does not parse; a scope prints as the parser read it, the same way
   [fmt_fn_needs] prints a function's own bound. *)
let show_needs (es : needs_elem list) : string =
  let elem = function
    | NeedsVar n -> n.txt
    | NeedsScope (path, scope) ->
      March_ast.Cap_request.scoped_text ~quote:quote_string (path, scope)
  in
  match es with
  | [ e ] -> elem e
  | es -> "(" ^ String.concat ", " (List.map elem es) ^ ")"

let rec right_needs (t : ty) : bool =
  match t with TyNeeds _ -> true | TyArrow (_, b) -> right_needs b | _ -> false

let rec fmt_ty = function
  | TyCon ({ txt; _ }, [])   -> txt
  | TyCon ({ txt; _ }, args) -> Printf.sprintf "%s(%s)" txt (fmt_tys args)
  | TyVar { txt; _ }         -> txt
  (* The abstract-refinement DEFINER (see [definer_chain]): print the
     shorthand back, which re-parses to the same tree, whereas the expanded
     form with `$x` cannot even be lexed. *)
  | TyArrow _ as t when definer_chain t <> None ->
    let doms, p, needs = Option.get (definer_chain t) in
    let dom_s d = match d with
      | TyRefine (d, Some { txt; _ }, ELit (LitBool true, _))
        when String.length txt >= 2 && String.sub txt 0 2 = "$x" -> fmt_ty_atom d
      | d -> Printf.sprintf "(%s)" (fmt_ty d) in
    Printf.sprintf "%s -> Bool[%s]%s" (String.concat " -> " (List.map dom_s doms)) p
      (match needs with Some es -> " needs " ^ show_needs es | None -> "")
  | TyArrow (a, b)           -> Printf.sprintf "%s -> %s" (fmt_ty_atom a) (fmt_ty b)
  | TyTuple tys              -> Printf.sprintf "(%s)" (fmt_tys tys)
  | TyRecord flds            ->
    let f (n, t) = Printf.sprintf "%s : %s" n.txt (fmt_ty t) in
    Printf.sprintf "{ %s }" (String.concat ", " (List.map f flds))
  | TyLinear (lin, t)        ->
    (match lin with Unrestricted | Ghost -> "" | Linear -> "linear " | Affine -> "affine ") ^ fmt_ty t
  | TyScoped t               -> "scoped " ^ fmt_ty_atom t
  (* Parenthesised except an arrow's own set, which a parameter position
     reads bare; a return position goes through [fmt_ty_atom]. *)
  | TyNeeds ((TyArrow _ as t), es) -> fmt_ty t ^ " needs " ^ show_needs es
  | TyNeeds (t, es)          -> Printf.sprintf "(%s needs %s)" (fmt_ty t) (show_needs es)
  | TyNat n                  -> string_of_int n
  | TyNatOp (op, a, b)       ->
    let s = match op with NatAdd -> "+" | NatMul -> "*" in
    Printf.sprintf "%s %s %s" (fmt_ty a) s (fmt_ty b)
  | TyChan (r, p)            -> Printf.sprintf "Chan(%s, %s)" r.txt p.txt
  (* The abstract-refinement shorthand `T[p]`: the parser marks it with the
     binder `_`, which a user cannot write, so it prints back as written. *)
  | TyRefine (base, Some { txt = "_"; _ }, EApp (EVar p, [ EVar { txt = "_"; _ } ], _)) ->
    Printf.sprintf "%s[%s]" (fmt_ty_atom base) p.txt
  | TyRefine (base, None, pred) ->
    Printf.sprintf "{ %s | %s }" (fmt_ty base) (!fmt_pred_ref pred)
  | TyRefine (base, Some n, pred) ->
    Printf.sprintf "{ %s : %s | %s }" n.txt (fmt_ty base) (!fmt_pred_ref pred)

and fmt_ty_atom t = match t with
  | TyArrow _ -> Printf.sprintf "(%s)" (fmt_ty t)
  | TyNeeds (TyArrow _ as a, es) -> Printf.sprintf "(%s needs %s)" (fmt_ty a) (show_needs es)
  | _ -> fmt_ty t

(* A type argument or tuple element is a plain type: a capture set there
   goes in parentheses. *)
and fmt_tys tys = String.concat ", " (List.map (fun t -> match t with TyNeeds _ -> fmt_ty_atom t | _ -> fmt_ty t) tys)

(* ------------------------------------------------------------------ *)
(* Patterns                                                            *)
(* ------------------------------------------------------------------ *)

(* The parser has no list-pattern node: it builds `[a, b]` as
   [Cons(a, Cons(b, Nil))] ([simple_pattern], Parser), the same constructor
   patterns a hand-written `Cons(a, Cons(b, Nil))` gives.  The two differ only
   in the constructor names' spans: every name of a bracket pattern carries
   the span of the whole `[...]`, so it starts at a `[` in the source, and a
   name the user wrote starts at its own first letter.  Without the source
   text (a bare [format_module m]) every pattern prints in constructor form. *)
let written_as_bracket (sp : span) =
  let lines = !cur_lines in
  let i = sp.start_line - 1 in
  i >= 0 && i < Array.length lines
  && sp.start_col >= 0 && sp.start_col < String.length lines.(i)
  && lines.(i).[sp.start_col] = '['

(** The elements of a pattern written as a list literal, [None] for any other
    pattern (a hand-written `Cons`/`Nil` included). *)
let list_pat_elems (p : pattern) : pattern list option =
  let rec go sp acc = function
    | PatCon ({ txt = "Nil"; span }, []) when span = sp -> Some (List.rev acc)
    | PatCon ({ txt = "Cons"; span }, [hd; tl]) when span = sp -> go sp (hd :: acc) tl
    | _ -> None
  in
  match p with
  | PatCon ({ txt = "Nil" | "Cons"; span }, _) when written_as_bracket span -> go span [] p
  | _ -> None

(** A variant's name as written: an atom variant (`:ok`) is stored without
    its colon, and is the only variant whose name starts lower-case. *)
let variant_name (n : name) =
  if String.length n.txt > 0
     && (match n.txt.[0] with 'a' .. 'z' | '_' -> true | _ -> false)
  then ":" ^ n.txt else n.txt

let rec fmt_pat p =
  match list_pat_elems p with
  | Some elems -> Printf.sprintf "[%s]" (fmt_pats elems)
  | None ->
  match p with
  | PatWild _                     -> "_"
  | PatVar { txt; _ }             -> txt
  | PatCon ({ txt; _ }, [])       -> txt
  | PatCon ({ txt; _ }, args)     -> Printf.sprintf "%s(%s)" txt (fmt_pats args)
  | PatAtom (name, [], _)         -> ":" ^ name
  | PatAtom (name, args, _)       -> Printf.sprintf ":%s(%s)" name (fmt_pats args)
  | PatTuple (ps, _)              -> Printf.sprintf "(%s)" (fmt_pats ps)
  | PatLit (lit, _)               -> fmt_lit lit
  | PatRecord (flds, _)           ->
    let f (n, p) =
      let ps = fmt_pat p in
      if ps = n.txt then n.txt else Printf.sprintf "%s: %s" n.txt ps
    in
    Printf.sprintf "{ %s }" (String.concat ", " (List.map f flds))
  (* [p as a as b] does not parse: the inner as-pattern keeps its parens. *)
  | PatAs ((PatAs _ as p), n, _)  -> Printf.sprintf "(%s) as %s" (fmt_pat p) n.txt
  | PatAs (p, n, _)               -> Printf.sprintf "%s as %s" (fmt_pat p) n.txt
  | PatOr (ps, _)               -> String.concat " | " (List.map fmt_pat ps)

and fmt_pats ps = String.concat ", " (List.map fmt_pat ps)

(* A `let` binds a [simple_pattern] (Parser): a name, `_`, a literal, a
   record, a tuple or a list literal.  Any other pattern was written in parentheses (`let
   (Pair(a, b)) = p`) and keeps them; bare, it did not parse. *)
let fmt_let_pat p =
  match p with
  | PatWild _ | PatVar _ | PatLit _ | PatRecord _ | PatTuple _ -> fmt_pat p
  (* `[a, b]` is a simple pattern too. *)
  | PatCon _ when list_pat_elems p <> None -> fmt_pat p
  | _ -> "(" ^ fmt_pat p ^ ")"


(* ------------------------------------------------------------------ *)
(* Parameters                                                          *)
(* ------------------------------------------------------------------ *)

let fmt_lin = function
  | Unrestricted -> "" | Linear -> "linear " | Affine -> "affine " | Ghost -> "ghost "

let fmt_param p =
  let l = fmt_lin p.param_lin in
  match p.param_ty with
  | None    -> l ^ p.param_name.txt
  | Some ty -> Printf.sprintf "%s%s : %s" l p.param_name.txt (fmt_ty ty)

(** Render a lambda's parameter list, e.g. [x], [(a, b)], [()]. *)
let fmt_lam_params = function
  | []  -> "()"
  | [p] when p.param_ty = None -> p.param_name.txt
  | ps  -> Printf.sprintf "(%s)" (String.concat ", " (List.map fmt_param ps))

(* ------------------------------------------------------------------ *)
(* Binding levels: where an operand needs parentheses                 *)
(* ------------------------------------------------------------------ *)

(* The parser drops parentheses ([LPAREN e RPAREN] yields plain [e]), so the
   formatter has to put back every pair the grammar needs (#1175).  Each
   expression gets a binding level from the grammar's own layering in
   lib/parser/parser.mly (expr > expr_pipe > expr_or > expr_and > expr_cmp >
   expr_add > expr_mul > expr_unary > expr_app > expr_field/expr_atom), and
   each operand position asks for a minimum level: an operand that binds
   looser than its position allows is wrapped in parentheses. *)
let lv_expr  = 0   (* a full [expr]: if / match / fn / assert *)
let lv_pipe  = 10  (* expr_pipe: [a |> f] *)
let lv_or    = 20
let lv_and   = 30
let lv_cmp   = 40  (* non-associative: both operands need lv_cmp + 1 *)
let lv_add   = 50
let lv_mul   = 60
let lv_unary = 70  (* [-e], [!e] *)
let lv_app   = 80  (* expr_app: [f(x)], [Con(x)] *)
let lv_atom  = 90  (* expr_field / expr_atom: what a callee or field base must be *)

(** The pattern and body of a lambda the parser built for a list
    comprehension ([mk_comp_lambda] in parser.mly): a plain name is the
    parameter, any other pattern is one `match` on the parameter `__celem`. *)
let comp_lambda = function
  | ELam ([ { param_name = { txt = "__celem"; _ }; _ } ],
          EMatch (EVar { txt = "__celem"; _ },
                  [ { branch_pat; branch_guard = None; branch_body } ], _), _) ->
    Some (branch_pat, branch_body)
  | ELam ([ { param_name; param_ty = None; param_lin = Unrestricted } ], body, _) ->
    Some (PatVar param_name, body)
  | _ -> None

(** A list comprehension, as (body, pattern, source, filter).  The parser
    stores `[e for p in xs, c]` as calls of the SINGLE names `List.map` and
    `List.filter`.  A written `List.map(...)` is a field access on `List`, so
    a name with a dot in it marks the comprehension; printed as the call, it
    read back as a different program and the round-trip check refused it. *)
let comprehension = function
  | EApp (EVar { txt = "List.map"; _ }, [ src; lam ], _) ->
    (match comp_lambda lam with
     | None -> None
     | Some (pat, body) ->
       match src with
       | EApp (EVar { txt = "List.filter"; _ }, [ s; flam ], _) ->
         (match comp_lambda flam with
          | Some (_, pred) -> Some (body, pat, s, Some pred)
          | None -> None)
       | _ -> Some (body, pat, src, None))
  | _ -> None

(** [spawn(Worker, a, b)] is stored as [ESpawn (ECon (Worker, [a; b], _))]:
    the actor's `init` arguments ride as the constructor's.  A written
    `spawn(Worker(a, b))` is the same tree, so both print in the comma form;
    it is the only one that can spell a lower-case name (`spawn(worker, a)`). *)
let spawn_with_args = function
  | ECon (n, (_ :: _ as xs), _) -> Some (n, xs)
  | _ -> None

(** Binding level of a binary infix operator, or [None]. *)
let infix_level = function
  | "||"          -> Some lv_or
  | "&&"          -> Some lv_and
  | "==" | "!=" | "<" | ">" | "<=" | ">=" -> Some lv_cmp
  | "+" | "-" | "++" | "+." | "-."        -> Some lv_add
  | "*" | "/" | "%" | "*." | "/."         -> Some lv_mul
  | _             -> None

(** Precedence rank of a binary infix operator (1 = loosest), or [None]. *)
let infix_prec op = Option.map (fun l -> l / 10 - 1) (infix_level op)

(** True if this expression is a binary infix application. *)
let is_infix_app = function
  | EApp (EVar { txt; _ }, [_; _], _) -> infix_level txt <> None
  | _ -> false

(** Get the infix precedence of an expression (for parenthesisation). *)
let expr_infix_prec = function
  | EApp (EVar { txt; _ }, [_; _], _) -> infix_prec txt
  | _ -> None

(** Try to reconstruct a list literal from Cons(a, Cons(b, Nil)) *)
let rec try_collect_list acc = function
  | ECon ({ txt = "Nil"; _ }, [], _) -> Some (List.rev acc)
  | ECon ({ txt = "Cons"; _ }, [hd; tl], _) -> try_collect_list (hd :: acc) tl
  | _ -> None

(** Try to reconstruct string interpolation from its desugared form:
      prefix ++ to_string(e1) ++ s1 ++ to_string(e2) ++ s2 ++ ...
    which is what [desugar_interp] in [lib/parser/parser.mly] emits, and which
    user code can also write by hand.

    The formatter runs on the PARSED module, before desugar, so it never sees
    the concat folding that desugar applies afterwards ([string_concat3] at
    three operands, [string_concat_n] at four or more).

    Returns Some (prefix_str, [(expr, suffix_str); ...]) if the pattern matches,
    where the original source was "prefix${e1}s1${e2}s2". *)
let try_collect_interp expr =
  (* Flatten left-associated ++ chain into a list of segments *)
  let rec flatten acc = function
    | EApp (EVar { txt = "++"; _ }, [lhs; rhs], _) ->
      flatten (rhs :: acc) lhs
    | e -> e :: acc
  in
  let segments = flatten [] expr in
  (* Pattern: LitString, to_string(e), LitString, to_string(e), LitString, ...
     where each to_string is the parser's [interp_to_string] ("$to_string").
     The first segment must be a LitString (the prefix).
     Then alternating to_string(expr) and LitString pairs.
     The chain always ends with a LitString or to_string(expr). *)
  match segments with
  | ELit (LitString prefix, _) :: rest ->
    let rec collect_pairs acc = function
      | [] -> Some (prefix, List.rev acc)
      | EApp (EVar { txt = "$to_string"; _ }, [e], _) :: ELit (LitString s, _) :: rest ->
        collect_pairs ((e, s) :: acc) rest
      (* Two interpolations with nothing between them ("${a}${b}"):
         [desugar_interp] emits no empty segment there. *)
      | EApp (EVar { txt = "$to_string"; _ }, [e], _) :: rest ->
        collect_pairs ((e, "") :: acc) rest
      | _ -> None
    in
    collect_pairs [] rest
  | _ -> None

(** A statement form: it only means something as a line of a block body, so
    in an expression position it is printed as a [do ... end] block. *)
let is_stmt_form = function
  | ELet _ | ELetFn _ | ELetQ _ | ELetStar _ -> true
  | EBlock (_ :: _ :: _, _) -> true
  | _ -> false

(** The binding level of [e] as the renderer prints it. *)
let rec level_of e =
  if March_ast.Bounded_pred.view e <> None then lv_expr else
  match e with
  | EIf _ | ERestrict _ | EMock _ | EMatch _ | ECond _ | ELam _ | EAssert _ | EProof _ -> lv_expr
  | EPipe _ -> lv_pipe
  | EBlock ([x], _) -> level_of x
  | EApp _ when comprehension e <> None -> lv_atom
  | EApp (EVar { txt = "++"; _ }, [_; _], _) when try_collect_interp e <> None -> lv_atom
  | EApp (EVar { txt = op; _ }, [_; _], _) when infix_level op <> None ->
    Option.get (infix_level op)
  | EApp (EVar { txt = ("negate" | "not"); _ }, [_], _) -> lv_unary
  | EApp _ -> lv_app
  | ECon ({ txt = "Cons"; _ }, [_; _], _) when try_collect_list [] e <> None -> lv_atom
  | ECon (_, _ :: _, _) -> lv_app
  | _ -> lv_atom

(** A call the renderer prints as [head(args)], as opposed to an operator
    application or a list literal, which are also [EApp] / [ECon] nodes. *)
let plain_call e =
  if March_ast.Bounded_pred.view e <> None then None else
  if comprehension e <> None then None else
  match e with
  | EApp (EVar { txt = "++"; _ }, [_; _], _) when try_collect_interp e <> None -> None
  | EApp (EVar { txt; _ }, [_; _], _) when infix_level txt <> None -> None
  | EApp (EVar { txt = ("negate" | "not"); _ }, [_], _) -> None
  | EApp (f, (_ :: _ as args), _) -> Some (`Fn f, args)
  | ECon ({ txt = "Cons"; _ }, [_; _], _) when try_collect_list [] e <> None -> None
  | ECon (n, (_ :: _ as args), _) -> Some (`Con n, args)
  | _ -> None

(** The direct subexpressions of [e]. *)
let children e =
  match e with
  | ELit _ | EVar _ | EHole _ | EResultRef _ | EDbg (None, _) -> []
  | EApp (f, args, _) -> f :: args
  | ECon (_, xs, _) | ETuple (xs, _) | EAtom (_, xs, _) | EBlock (xs, _) -> xs
  | ELam (_, b, _) | ELetFn (_, _, _, b, _) -> [b]
  | ELet (b, _) -> [b.bind_expr]
  | EMatch (s, arms, _) ->
    s :: List.concat_map
           (fun a -> Option.to_list a.branch_guard @ [a.branch_body]) arms
  | ERecord (fs, _) -> List.map snd fs
  | ERecordUpdate (b, fs, _) -> b :: List.map snd fs
  | EField (x, _, _) | EAnnot (x, _, _) | ESpawn (x, _) | EDbg (Some x, _)
  | EAssert (x, _) | ESigil (_, x, _) | ERefineMsg (x, _, _) -> [x]
  | EProof (p, _) -> proof_children p
  | EIf (c, t, f, _) -> [c; t; f]
  | ERestrict (es, b, _) -> es @ [b]
  | EMock (es, h, b, _) -> (es @ [ h ]) @ [b]
  | ECond (arms, _) -> List.concat_map (fun (c, b) -> [c; b]) arms
  | EPipe (a, b, _) | ESend (a, b, _) -> [a; b]
  | ELetQ (_, r, c, _) | ELetStar (_, r, c, _) -> [r; c]

(** True when [e] contains, anywhere inside it, a construct that can only be
    printed across lines (a match, a cond, a statement or a block of them).
    Every layout decision consults this, so a construct is never squeezed
    onto one line by a container that did not look inside it (#1174: lists,
    tuples, records, call arguments, operands and if branches all used to
    skip the check). *)
let rec needs_break e =
  match e with
  | EMatch _ | ECond _ | ELet _ | ELetFn _ | ELetQ _ | ELetStar _ | EProof _ -> true
  | EBlock (_ :: _ :: _, _) -> true
  | _ -> List.exists needs_break (children e)

let sigil_is_multiline content =
  match content with
  | ELit (LitString s, _) -> String.contains s '\n'
  | _ ->
    (* Check if it's an interpolation chain with multiline content *)
    match try_collect_interp content with
    | Some (prefix, parts) ->
      String.contains prefix '\n' ||
      List.exists (fun (_, s) -> String.contains s '\n') parts
    | None -> false

(** True if [e] is printed on multiple lines: it [needs_break], or it is (or
    its trailing lambda body is) a multi-line sigil, which reads better on
    lines of its own. *)
let rec is_multiline e =
  needs_break e ||
  (match e with
   | ESigil (_, content, _) -> sigil_is_multiline content
   | ELam (_, body, _) -> is_multiline body
   | EApp _ | ECon _ ->
     (match plain_call e with Some (_, args) -> trailing_multiline args | None -> false)
   | _ -> false)

(** True when the last argument, followed through any chain of wrapper
    calls/constructors in tail position (e.g. [Thunk(fn _ -> ...)] passed
    as the last arg of [GenTree(...)]), bottoms out in a lambda whose body
    needs multi-line rendering — the "trailing block" call shape, e.g.
    [List.map(xs, fn x -> <multi-statement body> )]. *)
and trailing_multiline args =
  match List.rev args with
  | ELam (_, body, _) :: _ -> is_multiline body
  | last :: _ ->
    (match plain_call last with Some (_, a) -> trailing_multiline a | None -> false)
  | [] -> false

(** A lambda body made only of [let] bindings ahead of a final expression:
    the only shape [fn x ->] may continue with on the following lines outside
    a call argument (parser.mly [lambda_body]).  Anything else is wrapped in
    [do ... end], or a bare statement would end the lambda and change the
    program. *)
let rec lets_only_body e =
  match e with
  | EBlock ((_ :: _ :: _ as es), _) ->
    let rec go = function
      | [last] -> lets_only_body last
      | ELet _ :: rest -> go rest
      | _ -> false
    in
    go es
  | ELetQ (_, _, c, _) | ELetStar (_, _, c, _) -> lets_only_body c
  | ELet _ | ELetFn _ | EBlock ([], _) -> false
  | _ -> true

(* ------------------------------------------------------------------ *)
(* Expressions                                                         *)
(* ------------------------------------------------------------------ *)

(** The span of a block statement, for keeping the source's blank lines
    between statements; [None] for a node that carries no span of its own. *)
let stmt_span e =
  let o = Obj.repr e in
  if Obj.is_block o && Obj.size o >= 1 then
    let last = Obj.field o (Obj.size o - 1) in
    if is_span_obj last then Some (Obj.obj last : span) else None
  else None

(* One renderer serves every position.  [render ind lvl e] is [e]'s text for
   a position that needs binding level [lvl], parenthesised when [e] binds
   looser.  The text begins on a line indented [ind] levels; a construct that
   must span lines is emitted by the block emitters below into a scratch
   buffer at that indentation ([sub_block]), so its continuation lines carry
   their absolute indentation and the text can be dropped into any line.
   There is no placeholder: every construct prints in full (#1174). *)
let rec render ind lvl e =
  let s = render_raw ind e in
  if level_of e < lvl then "(" ^ s ^ ")" else s

(** The text the block emitter [f] writes when started at indentation [ind],
    minus the first line's indentation and the final newline. *)
and sub_block ind f =
  let c = { buf = Buffer.create 256; indent = ind; comments = [||]; com_idx = 0 } in
  f c;
  let s = Buffer.contents c.buf in
  let pre = 2 * ind in
  let n = String.length s in
  let s = if n >= pre then String.sub s pre (n - pre) else s in
  let n = String.length s in
  if n > 0 && s.[n - 1] = '\n' then String.sub s 0 (n - 1) else s

(** [e] (a statement form) as a [do ... end] block. *)
and do_block ind e =
  sub_block ind (fun c ->
    line c "do";
    indented c (fun () -> emit_body c e);
    line c "end")

(** A callee: [f] in [f(args)].  A bare constructor is parenthesised too, or
    [(Foo)(x)] would come back as the constructor application [Foo(x)]. *)
and callee ind f =
  match f with
  | ECon (n, [], _) -> "(" ^ n.txt ^ ")"
  | _ -> render ind lv_atom f

and call_head ind = function
  | `Fn f -> callee ind f
  | `Con (n : name) -> n.txt

and render_raw ind e =
  let r lvl x = render ind lvl x in
  let args xs = String.concat ", " (List.map (r lv_expr) xs) in
  match March_ast.Bounded_pred.view e with
  | Some q ->
    let domain = match q.domain with
      | March_ast.Bounded_pred.Range (lo, hi) -> r lv_add lo ^ ".." ^ r lv_add hi
      | March_ast.Bounded_pred.Elements set -> r lv_expr set in
    (if q.kind = March_ast.Bounded_pred.Forall then "forall " else "exists ")
    ^ q.binder.txt ^ " in " ^ domain ^ ", " ^ r lv_expr q.body
  | None -> match e with
  | ELit (lit, _)               -> fmt_lit lit
  | EVar { txt; _ }             -> txt
  (* Reconstruct list literals: Cons(a, Cons(b, Nil)) → [a, b] *)
  | ECon ({ txt = "Cons"; _ }, [_; _], _) when try_collect_list [] e <> None ->
    Printf.sprintf "[%s]" (args (Option.get (try_collect_list [] e)))
  | ECon ({ txt = "Nil"; _ }, [], _) -> "[]"
  | ECon ({ txt; _ }, [], _)    -> txt
  | ECon ({ txt; _ }, xs, _)    -> Printf.sprintf "%s(%s)" txt (args xs)
  (* Reconstruct string interpolation: ++ chain → "${expr}" *)
  | EApp (EVar { txt = "++"; _ }, [_; _], _) when try_collect_interp e <> None ->
    let prefix, parts = Option.get (try_collect_interp e) in
    let segs = prefix :: List.map snd parts in
    let last = List.nth segs (List.length segs - 1) in
    let needs_triple =
      List.exists (fun s -> String.contains s '\n') segs
      && List.for_all (fun s -> not (contains_sub s {|"""|} || contains_sub s {|\$|})) segs
      && not (String.length last > 0 && last.[String.length last - 1] = '"')
    in
    let esc s = if needs_triple then escape_triple s else escape_string s in
    let buf = Buffer.create 64 in
    let quote = if needs_triple then "\"\"\"" else "\"" in
    Buffer.add_string buf quote;
    Buffer.add_string buf (esc prefix);
    List.iter (fun (x, seg) ->
      Buffer.add_string buf "${";
      Buffer.add_string buf (r lv_expr x);
      Buffer.add_char buf '}';
      Buffer.add_string buf (esc seg)
    ) parts;
    Buffer.add_string buf quote;
    Buffer.contents buf
  | EApp (EVar { txt = op; _ }, [a; b], _) when infix_level op <> None ->
    (* Left-associative operators take an equal-level left operand; a
       comparison is non-associative, so [(a == b) == c] keeps its parens. *)
    let p = Option.get (infix_level op) in
    let lp = if p = lv_cmp then p + 1 else p in
    Printf.sprintf "%s %s %s" (r lp a) op (r (p + 1) b)
  | EApp (EVar { txt = "negate"; _ }, [x], _) ->
    (* [-(-x)] must not print as [--x], which lexes as a comment. *)
    let s = r lv_unary x in
    if String.length s > 0 && s.[0] = '-' then "-(" ^ s ^ ")" else "-" ^ s
  | EApp (EVar { txt = "not"; _ }, [x], _) -> "!" ^ r lv_unary x
  | EApp _ when comprehension e <> None ->
    (match Option.get (comprehension e) with
     | body, pat, src, None ->
       Printf.sprintf "[%s for %s in %s]" (r lv_expr body) (fmt_pat pat) (r lv_expr src)
     | body, pat, src, Some pred ->
       Printf.sprintf "[%s for %s in %s, %s]"
         (r lv_expr body) (fmt_pat pat) (r lv_expr src) (r lv_expr pred))
  | EApp (f, xs, _)             -> Printf.sprintf "%s(%s)" (callee ind f) (args xs)
  | ELam (params, body, _)      ->
    let ps = fmt_lam_params params in
    if is_stmt_form body then Printf.sprintf "fn %s -> %s" ps (do_block ind body)
    else Printf.sprintf "fn %s -> %s" ps (r lv_expr body)
  | EBlock ([], _)              -> ""
  | EBlock ([x], _)             -> render_raw ind x
  | EBlock _ | ELet _ | ELetFn _ | ELetQ _ | ELetStar _ -> do_block ind e
  | EMatch (subj, arms, _)      -> sub_block ind (fun c -> emit_match c subj arms)
  | ECond (arms, _)             -> sub_block ind (fun c -> emit_cond c arms)
  | ETuple (xs, _)              -> Printf.sprintf "(%s)" (args xs)
  | ERecord (flds, _)           ->
    let f (n, x) = Printf.sprintf "%s: %s" n.txt (r lv_expr x) in
    Printf.sprintf "{ %s }" (String.concat ", " (List.map f flds))
  | ERecordUpdate (b, flds, _)  ->
    let f (n, v) = Printf.sprintf "%s: %s" n.txt (r lv_expr v) in
    Printf.sprintf "{ %s with %s }" (r lv_pipe b) (String.concat ", " (List.map f flds))
  | EField (x, n, _)            -> Printf.sprintf "%s.%s" (r lv_atom x) n.txt
  | EIf (c, t, f, _)            ->
    if needs_break c || needs_break t || needs_break f then
      sub_block ind (fun cx -> emit_if_lines cx c t f)
    else
      Printf.sprintf "if %s do %s else %s end" (r lv_pipe c) (r lv_expr t) (r lv_expr f)
  | ERestrict (es, b, _)        ->
    if needs_break b || List.exists needs_break es then
      sub_block ind (fun cx -> emit_restrict_lines cx es b)
    else
      Printf.sprintf "restrict %s do %s end"
        (String.concat ", " (List.map (r lv_pipe) es)) (r lv_expr b)
  | EMock (es, h, b, _)         ->
    if needs_break b || needs_break h || List.exists needs_break es then
      sub_block ind (fun cx -> emit_mock_lines cx es h b)
    else
      Printf.sprintf "mock %s with %s do %s end"
        (String.concat ", " (List.map (r lv_pipe) es)) (r lv_pipe h) (r lv_expr b)
  | EPipe (a, b, _)             -> Printf.sprintf "%s |> %s" (r lv_pipe a) (r lv_or b)
  | EAnnot (x, t, _)            -> Printf.sprintf "(%s : %s)" (r lv_pipe x) (fmt_ty t)
  | EHole (None, _)             -> "?"
  | EHole (Some n, _)           -> "?" ^ n.txt
  | EAtom (name, [], _)         -> ":" ^ name
  | EAtom (name, xs, _)         -> Printf.sprintf ":%s(%s)" name (args xs)
  | ESend (cap, msg, _)         -> Printf.sprintf "send(%s, %s)" (r lv_expr cap) (r lv_expr msg)
  | ESpawn (a, _)               ->
    (match spawn_with_args a with
     | Some (n, xs) -> Printf.sprintf "spawn(%s, %s)" n.txt (args xs)
     | None -> Printf.sprintf "spawn(%s)" (r lv_expr a))
  | EResultRef None             -> "v"
  | EResultRef (Some n)         -> Printf.sprintf "v(%d)" n
  | EDbg (None, _)              -> "dbg()"
  | EDbg (Some x, _)            -> Printf.sprintf "dbg(%s)" (r lv_expr x)
  | EAssert (x, _)              -> Printf.sprintf "assert %s" (r lv_expr x)
  (* A proof statement is always written one construct per line. *)
  | EProof _                    -> sub_block ind (fun c -> emit_stmt c e)
  | ESigil (name, content, _)   -> Printf.sprintf "~%s%s" name (r lv_atom content)
  | ERefineMsg (inner, msg, sp) ->
    Printf.sprintf "%s else %s" (r lv_expr inner) (render_raw ind (ELit (LitString msg, sp)))

(** Returns true if we should break this expression across lines,
    considering the current indentation level. *)
and should_break indent_lvl expr =
  is_multiline expr ||
  String.length (render indent_lvl lv_expr expr) + indent_lvl * 2 > 80

(* ------------------------------------------------------------------ *)
(* Expressions — block (multi-line) renderer                          *)
(* ------------------------------------------------------------------ *)

(** Emit expression [e] as one or more statements at current indentation. *)
and emit_stmt ctx e =
  let ex x = render ctx.indent lv_expr x in
  match e with
  | EBlock ([], _) -> ()
  | EBlock ([x], _) -> emit_stmt ctx x
  | EBlock _ ->
    (* A block nested inside a block keeps its own scope: printed as
       [do ... end], never spliced into the enclosing statements. *)
    line ctx "do";
    indented ctx (fun () -> emit_body ctx e);
    line ctx "end"

  | ELet (b, _) ->
    let ty  = match b.bind_ty with
      | None   -> ""
      | Some t -> Printf.sprintf " : %s" (fmt_ty t)
    in
    (* `linear let x`, not `let linear x`, which does not parse. *)
    let lhs = Printf.sprintf "%slet %s%s" (fmt_lin b.bind_lin) (fmt_let_pat b.bind_pat) ty in
    if is_stmt_form b.bind_expr then begin
      line ctx (lhs ^ " = do");
      indented ctx (fun () -> emit_body ctx b.bind_expr);
      line ctx "end"
    end else if should_break (ctx.indent + 1) b.bind_expr then begin
      line ctx (lhs ^ " =");
      indented ctx (fun () -> emit_stmt ctx b.bind_expr)
    end else
      line ctx (Printf.sprintf "%s = %s" lhs (ex b.bind_expr))

  | EMatch (subj, arms, _) ->
    emit_match ctx subj arms

  | ECond (arms, _) ->
    emit_cond ctx arms

  | EIf (c, t, e, _) ->
    emit_if ctx c t e

  | ERestrict (es, b, _) ->
    emit_restrict ctx es b

  | EMock (es, h, b, _) ->
    emit_mock ctx es h b

  | EPipe _ ->
    emit_pipe_chain ctx e

  | ELetFn (name, ps, ret, body, _) ->
    let ty = match ret with None -> "" | Some t -> Printf.sprintf " : %s" (fmt_ty t) in
    line ctx (Printf.sprintf "fn %s(%s)%s do"
      name.txt (String.concat ", " (List.map fmt_param ps)) ty);
    indented ctx (fun () -> emit_body ctx body);
    line ctx "end"

  | ELetQ (p, r, cont, _) ->
    emit_bind_line ctx (Printf.sprintf "let? %s" (fmt_let_pat p)) r;
    emit_body ctx cont

  | ELetStar (p, r, cont, _) ->
    emit_bind_line ctx (Printf.sprintf "let* %s" (fmt_let_pat p)) r;
    emit_body ctx cont

  | ESigil (name, content, _) when sigil_is_multiline content ->
    emit_sigil_multiline ctx name content

  | ELam (params, body, _) when is_multiline body ->
    if lets_only_body body then begin
      line ctx (Printf.sprintf "fn %s ->" (fmt_lam_params params));
      indented ctx (fun () -> emit_body ctx body)
    end else
      line ctx (ex e)

  | (EApp _ | ECon _) when (match plain_call e with
                            | Some (_, args) -> trailing_multiline args
                            | None -> false) ->
    let head, args = Option.get (plain_call e) in
    emit_call_multiline ctx ~prefix:"" ~head:(call_head ctx.indent head) args

  (* A list or record literal too wide for the 80-column budget breaks one
     element (field) per line. Until 2026-09-11 literals had NO multi-line
     renderer at all, so a 19,509-character list of records came out on one
     line (specs/todos/2026-08-03-formatter-collapses-multiline-literals.md);
     the width budget existed but was never consulted for them. A literal
     that fits stays inline byte for byte. An element that is itself a single
     over-wide atom (one long string, one `++` chain) still yields an
     over-width line: nothing here splits atoms. *)
  | ECon ({ txt = "Cons"; _ }, [_; _], _)
    when try_collect_list [] e <> None && should_break ctx.indent e ->
    emit_literal_multiline ctx ~suffix:"" e

  | ERecord ((_ :: _), _) when should_break ctx.indent e ->
    emit_literal_multiline ctx ~suffix:"" e

  | EProof (p, _) -> emit_proof ctx p

  | _ -> emit_wide ctx ~suffix:"" e

(** [e] followed by [suffix] on a line of its own, broken across lines when
    it does not fit in 80 columns: a call one argument per line, a [++] chain
    one operand per line (the operator ending each line but the last), a
    list or record literal one element per line.  Anything else, or anything
    that fits, is one line.  Without this a call or a string concatenation
    written across lines came back on a single line hundreds of columns
    wide. *)
and emit_wide ctx ~suffix e =
  let ex x = render ctx.indent lv_expr x in
  let s = ex e in
  if is_multiline e || String.length s + String.length suffix + ctx.indent * 2 <= 80 then
    line ctx (s ^ suffix)
  else
    match e with
    | ECon ({ txt = "Cons"; _ }, [_; _], _) when try_collect_list [] e <> None ->
      emit_literal_multiline ctx ~suffix e
    | ERecord ((_ :: _), _) -> emit_literal_multiline ctx ~suffix e
    | EApp (EVar { txt = "++"; _ }, [_; _], _) when try_collect_interp e = None ->
      (* `++` is left-associative: the chain is its left spine. *)
      let rec spine acc = function
        | EApp (EVar { txt = "++"; _ }, [l; r], _) -> spine (r :: acc) l
        | first -> (first, acc)
      in
      let first, rest = spine [] e in
      line ctx (render ctx.indent lv_add first ^ " ++");
      let n = List.length rest in
      List.iteri (fun i seg ->
        let seg_s = render ctx.indent lv_mul seg in
        line ctx (if i = n - 1 then seg_s ^ suffix else seg_s ^ " ++")) rest
    | _ ->
      match plain_call e with
      | Some (head, (_ :: _ as args)) when not (trailing_multiline args) ->
        line ctx (call_head ctx.indent head ^ "(");
        let n = List.length args in
        indented ctx (fun () ->
          List.iteri (fun i a ->
            emit_wide ctx ~suffix:(if i = n - 1 then "" else ",") a) args);
        line ctx (")" ^ suffix)
      | _ -> line ctx (s ^ suffix)

(** [kw = r] for a [let?] / [let*] binding, breaking after [=] when [r]
    does not fit. *)
and emit_bind_line ctx kw r =
  if should_break (ctx.indent + 1) r then begin
    line ctx (kw ^ " =");
    indented ctx (fun () -> emit_stmt ctx r)
  end else
    line ctx (Printf.sprintf "%s = %s" kw (render ctx.indent lv_expr r))

(** A proof statement, one construct per line so it re-parses: a hint that is
    one call stays on the `by` line; anything else is a `do … end` block, as is
    a `with fuel` body.  A calc term that is a comparison or a Boolean
    connective gets parentheses (steps are read at the additive level). *)
and emit_proof ctx p =
  let is_call = function EApp _ | ECon _ | EVar _ -> true | _ -> false in
  let operand e =
    match e with
    | EApp (EVar { txt = ("==" | "!=" | "<" | "<=" | ">" | ">=" | "&&" | "||"); _ }, [ _; _ ], _) ->
      "(" ^ (render ctx.indent lv_expr) e ^ ")"
    | _ -> (render ctx.indent lv_expr) e
  in
  let with_hint prefix hs =
    match hs with
    | [] -> line ctx prefix
    | [ h ] when is_call h && not (is_multiline h) -> line ctx (prefix ^ " by " ^ (render ctx.indent lv_expr) h)
    | hs ->
      line ctx (prefix ^ " by do");
      indented ctx (fun () -> List.iter (emit_stmt ctx) hs);
      line ctx "end"
  in
  match p with
  | PAssertBy (e, hs) -> with_hint ("assert " ^ (render ctx.indent lv_expr) e) hs
  | PExistsBy (e, witness) ->
    line ctx ("assert " ^ render ctx.indent lv_expr e ^ " by witness = " ^ render ctx.indent lv_expr witness)
  | PReveal f -> line ctx ("reveal " ^ (render ctx.indent lv_expr) f)
  | PWithFuel (f, n, body) ->
    line ctx (Printf.sprintf "with fuel(%s, %d) do" ((render ctx.indent lv_expr) f) n);
    indented ctx (fun () -> List.iter (emit_stmt ctx) body);
    line ctx "end"
  | PCalc (e0, steps) ->
    line ctx "calc do";
    indented ctx (fun () ->
        line ctx (operand e0);
        List.iter (fun s -> with_hint (s.cs_op ^ " " ^ operand s.cs_rhs) s.cs_hint) steps);
    line ctx "end"

(** Emit a too-wide list or record literal across lines, with [suffix]
    (a trailing "," when this literal is itself an element of an enclosing
    broken literal) appended to the closing bracket. Elements recurse: a
    record that fits on one line inside a broken list stays inline; one that
    does not breaks at the next indent level. *)
and emit_literal_multiline ctx ~suffix e =
  let ex x = render ctx.indent lv_expr x in
  let emit_elem el is_last =
    let sfx = if is_last then "" else "," in
    match el with
    | ECon ({ txt = "Cons"; _ }, [_; _], _)
      when try_collect_list [] el <> None && should_break ctx.indent el ->
      emit_literal_multiline ctx ~suffix:sfx el
    | ERecord ((_ :: _), _) when should_break ctx.indent el ->
      emit_literal_multiline ctx ~suffix:sfx el
    | _ -> emit_wide ctx ~suffix:sfx el
  in
  let emit_elems elems =
    let n = List.length elems in
    List.iteri (fun i el -> emit_elem el (i = n - 1)) elems
  in
  match e with
  | ERecord (flds, _) ->
    line ctx "{";
    indented ctx (fun () ->
      let n = List.length flds in
      List.iteri (fun i (name, v) ->
        let sfx = if i = n - 1 then "" else "," in
        let head = name.txt ^ ": " in
        match v with
        | (ECon ({ txt = "Cons"; _ }, [_; _], _) | ERecord ((_ :: _), _))
          (* The width counts the field name and the trailing comma: a
             [should_break] test on the value alone let an 83-column line
             through. *)
          when not (is_multiline v)
               && String.length head + String.length (ex v) + String.length sfx
                  + ctx.indent * 2 > 80 ->
          line ctx (head ^ (match v with ERecord _ -> "{" | _ -> "["));
          (* Re-enter through the element path so nested literals break at
             the next level; the opener was emitted with the field name. *)
          (match v with
           | ERecord (inner, _) ->
             indented ctx (fun () ->
               let m = List.length inner in
               List.iteri (fun j (nm, iv) ->
                 line ctx (Printf.sprintf "%s: %s%s" nm.txt (ex iv)
                             (if j = m - 1 then "" else ","))) inner);
             line ctx ("}" ^ sfx)
           | _ ->
             let elems = match try_collect_list [] v with Some es -> es | None -> [] in
             indented ctx (fun () -> emit_elems elems);
             line ctx ("]" ^ sfx))
        | _ -> line ctx (Printf.sprintf "%s%s%s" head (ex v) sfx)) flds);
    line ctx ("}" ^ suffix)
  | _ ->
    let elems = match try_collect_list [] e with Some es -> es | None -> [] in
    line ctx "[";
    indented ctx (fun () -> emit_elems elems);
    line ctx ("]" ^ suffix)

(** Emit a call whose last argument, possibly through a chain of wrapper
    calls/constructors in tail position (e.g. [Thunk(fn _ -> ...)] as the
    last arg of [GenTree(...)]), bottoms out in a lambda needing a
    multi-line body:
      [Head(arg1, ..., Wrapper(fn params ->]
        <indented body>
      [))]
    The body is a call argument's lambda body (parser.mly
    [call_arg_lambda_body]), which may hold any statements.
    [prefix] is prepended to the head line (e.g. ["|> "] inside a pipe
    chain); [head] is the already-rendered outermost callee. *)
and emit_call_multiline ctx ~prefix ~head args =
  let ind = ctx.indent in
  let buf = Buffer.create 64 in
  Buffer.add_string buf prefix;
  let rec walk head args =
    let init_args, last = match List.rev args with
      | last :: rest -> (List.rev rest, last)
      | [] -> invalid_arg "emit_call_multiline: no arguments"
    in
    let sep = if init_args = [] then "" else ", " in
    let args_s = String.concat ", " (List.map (render ind lv_expr) init_args) in
    (* Leading arguments too wide for the head line break as they would on
       a line of their own. *)
    let args_s =
      if Buffer.length buf + String.length head + String.length args_s + 2 * ind <= 80 then args_s
      else String.concat ", " (List.map (wide_text ctx ~extra:0 lv_expr) init_args)
    in
    match last, plain_call last with
    | ELam (params, body, _), _ ->
      Buffer.add_string buf
        (Printf.sprintf "%s(%s%sfn %s ->" head args_s sep (fmt_lam_params params));
      (body, 1)
    | _, Some (h, nested_args) ->
      Buffer.add_string buf (Printf.sprintf "%s(%s%s" head args_s sep);
      let (body, depth) = walk (call_head ind h) nested_args in
      (body, depth + 1)
    | _ -> invalid_arg "emit_call_multiline: no trailing lambda"
  in
  let (body, depth) = walk head args in
  line ctx (Buffer.contents buf);
  indented ctx (fun () -> emit_body ctx body);
  line ctx (String.make depth ')')

(** [e] as text for a position on the current line that needs binding level
    [lvl], with [extra] columns of the line already taken: [render] when it
    fits, else the {!emit_wide} layout (whose continuation lines carry their
    own indentation). *)
and wide_text ctx ~extra lvl e =
  let s = render ctx.indent lvl e in
  if is_multiline e || level_of e < lvl
     || String.length s + extra + 2 * ctx.indent <= 80 then s
  else sub_block ctx.indent (fun c -> emit_wide c ~suffix:"" e)

(** Emit the body of a fn / match arm — unwraps a single EBlock. *)
and emit_body ctx body =
  match body with
  | EBlock (es, _) ->
    (* A blank line between two statements in the source stays. *)
    ignore (List.fold_left (fun prev e ->
        (match prev, stmt_span e with
         | Some (p : span), Some (sp : span) when blank_between p.end_line sp.start_line ->
           nl ctx
         | _ -> ());
        emit_stmt ctx e;
        match stmt_span e with
        | Some sp -> Some sp
        | None -> None) None es)
  | _ -> emit_stmt ctx body

(** One match (or cond) arm: [head -> body], or [head -> do ... end] when
    the body does not fit on the line. *)
and emit_arm ctx head body =
  if should_break (ctx.indent + 1) body then begin
    line ctx (Printf.sprintf "%s -> do" head);
    indented ctx (fun () -> emit_body ctx body);
    line ctx "end"
  end else
    line ctx (Printf.sprintf "%s -> %s" head (render ctx.indent lv_expr body))

and emit_match ctx subj arms =
  line ctx (Printf.sprintf "match %s do" (wide_text ctx ~extra:9 lv_pipe subj));
  List.iter (fun arm ->
    let guard = match arm.branch_guard with
      | None   -> ""
      | Some g -> " when " ^ render ctx.indent lv_pipe g
    in
    emit_arm ctx (fmt_pat arm.branch_pat ^ guard) arm.branch_body
  ) arms;
  line ctx "end"

(** The subject-less [match do cond -> body ... end] (it had no emitter, and
    its inline form was the placeholder [match do ... end], #1174). *)
and emit_cond ctx arms =
  line ctx "match do";
  List.iter (fun (c, body) ->
    emit_arm ctx (render ctx.indent lv_pipe c) body) arms;
  line ctx "end"

and emit_if ctx cond then_ else_ =
  if is_multiline cond || is_multiline then_ || is_multiline else_ then
    emit_if_lines ctx cond then_ else_
  else begin
    let cs = render ctx.indent lv_pipe cond in
    let ts = render ctx.indent lv_expr then_ in
    let es = render ctx.indent lv_expr else_ in
    let inline_len =
      ctx.indent * 2 + 3 + String.length cs + 4 + String.length ts + 6 + String.length es + 4
    in
    if inline_len <= 80 then
      line ctx (Printf.sprintf "if %s do %s else %s end" cs ts es)
    else
      emit_if_lines ctx cond then_ else_
  end

and emit_restrict ctx es body =
  if List.exists is_multiline es || is_multiline body then
    emit_restrict_lines ctx es body
  else begin
    let ess = String.concat ", " (List.map (render ctx.indent lv_pipe) es) in
    let bs = render ctx.indent lv_expr body in
    if ctx.indent * 2 + 9 + String.length ess + 4 + String.length bs + 4 <= 80 then
      line ctx (Printf.sprintf "restrict %s do %s end" ess bs)
    else
      emit_restrict_lines ctx es body
  end

and emit_restrict_lines ctx es body =
  line ctx (Printf.sprintf "restrict %s do"
    (String.concat ", " (List.map (render ctx.indent lv_pipe) es)));
  indented ctx (fun () -> emit_body ctx body);
  line ctx "end"

(* A mock is always written on lines: its handler is usually a record. *)
and emit_mock ctx es h body = emit_mock_lines ctx es h body

and emit_mock_lines ctx es h body =
  line ctx (Printf.sprintf "mock %s with %s do"
    (String.concat ", " (List.map (render ctx.indent lv_pipe) es))
    (render ctx.indent lv_pipe h));
  indented ctx (fun () -> emit_body ctx body);
  line ctx "end"

and emit_if_lines ctx cond then_ else_ =
  line ctx (Printf.sprintf "if %s do" (render ctx.indent lv_pipe cond));
  emit_if_branch ctx then_;
  line ctx "else";
  emit_if_branch ctx else_;
  line ctx "end"

(** Emit an if/then/else branch.  A multi-statement branch is wrapped in
    [do...end] (the branch is a [block_body], so this is the same tree). *)
and emit_if_branch ctx e =
  match e with
  | EBlock (_ :: _ :: _, _) ->
    indented ctx (fun () ->
      line ctx "do";
      indented ctx (fun () -> emit_body ctx e);
      line ctx "end")
  | _ ->
    indented ctx (fun () -> emit_stmt ctx e)

and emit_sigil_multiline ctx name content =
  (* The content is printed exactly as written, newlines and leading
     whitespace included.  It used to be re-indented (common indentation
     stripped, the first newline and trailing blanks dropped), which changed
     the string the sigil receives: a ~H template's output bytes, or the
     structure of a ~yaml block.  Content a triple-quoted string cannot spell
     falls back to an ordinary escaped string. *)
  let segs = match content with
    | ELit (LitString s, _) -> Some (s, [])
    | _ -> try_collect_interp content
  in
  let spellable (prefix, parts) =
    let all = prefix :: List.map snd parts in
    let last = List.nth all (List.length all - 1) in
    List.for_all (fun s ->
        not (contains_sub s {|"""|} || contains_sub s {|\$|} || String.contains s '\r'))
      all
    && not (String.length last > 0 && last.[String.length last - 1] = '"')
  in
  match segs with
  | Some ((prefix, parts) as sp) when spellable sp ->
    let buf = Buffer.create 256 in
    Buffer.add_string buf (Printf.sprintf "~%s\"\"\"" name);
    Buffer.add_string buf (escape_triple prefix);
    List.iter (fun (e, seg) ->
      Buffer.add_string buf "${";
      Buffer.add_string buf (render ctx.indent lv_expr e);
      Buffer.add_char buf '}';
      Buffer.add_string buf (escape_triple seg)
    ) parts;
    Buffer.add_string buf "\"\"\"";
    line ctx (Buffer.contents buf)
  | _ ->
    line ctx (Printf.sprintf "~%s%s" name (render ctx.indent lv_atom content))

and emit_pipe_chain ctx expr =
  (* Collect the pipe chain from left to right.  The head is a pipe's left
     operand (expr_pipe) and each stage a right operand (expr_or), so an
     if / match / fn / pipe there keeps its parentheses. *)
  let rec collect acc = function
    | EPipe (lhs, rhs, _) -> collect (rhs :: acc) lhs
    | e -> (e, acc)
  in
  let (head, stages) = collect [] expr in
  let any_multiline = is_multiline head || List.exists is_multiline stages in
  let head_s () = render ctx.indent lv_pipe head in
  let stage_s s = render ctx.indent lv_or s in
  let trailing e =
    match plain_call e with
    | Some (h, args) when trailing_multiline args -> Some (h, args)
    | _ -> None
  in
  let inline () =
    head_s () ^ String.concat "" (List.map (fun s -> " |> " ^ stage_s s) stages)
  in
  if not any_multiline && ctx.indent * 2 + String.length (inline ()) <= 80 then
    line ctx (inline ())
  else begin
    (match trailing head with
     | Some (h, args) ->
       emit_call_multiline ctx ~prefix:"" ~head:(call_head ctx.indent h) args
     | None -> line ctx (head_s ()));
    indented ctx (fun () ->
      List.iter (fun stage ->
        match trailing stage with
        | Some (h, args) ->
          emit_call_multiline ctx ~prefix:"|> " ~head:(call_head ctx.indent h) args
        | None -> line ctx ("|> " ^ stage_s stage)
      ) stages)
  end

(** Render an expression with no enclosing context (a full [expr] position
    at indentation 0).  Constructs that need several lines come back with
    embedded newlines; nothing is ever summarised. *)
let expr_inline e = render 0 lv_expr e

let fmt_fn_param = function
  | FPPat  p -> fmt_pat p
  | FPNamed p -> fmt_param p
  | FPDefault (p, default_e) ->
    (* The default value is part of the program: it used to print as `_`. *)
    fmt_param p ^ " \\\\ " ^ render 0 lv_pipe default_e


(* ------------------------------------------------------------------ *)
(* Declarations                                                        *)
(* ------------------------------------------------------------------ *)

(** Extract the span from any declaration (for comment flushing). *)
let get_span = function
  | DFn (_, s) | DLet (_, _, s) | DType (_, _, _, _, s) | DAlwaysLinearType (_, _, _, _, _, s)
  | DMod (_, _, _, s) | DProtocol (_, _, s) | DActor (_, _, _, s)
  | DSig (_, _, s) | DInterface (_, s) | DImpl (_, s) | DExtern (_, s)
  | DUse (_, s) | DAlias (_, s) | DNeeds (_, s) | DProofCap (_, _, s) | DApp (_, s)
  | DDeriving (_, _, s) | DSatisfy (_, _, s) | DTest (_, s) | DDescribe (_, _, s) | DSetup (_, s) | DSetupAll (_, s)
  | DTransitions (_, _, s) | DOpts (_, s) -> s

(** Declarations that read as a list rather than as separate paragraphs: a run
    of imports or a run of capability declarations stays tight, with blank lines
    only at the boundaries of the run.  Everything else keeps one blank line
    between declarations. *)
let compact_group = function
  | DUse _ | DAlias _ -> Some `Imports
  | DNeeds _ | DProofCap _ | DOpts _ -> Some `Caps
  | _ -> None

(** Two adjacent declarations belong to the same run only if both are compact
    and of the same kind. *)
let same_compact_run a b =
  match compact_group a, compact_group b with
  | Some x, Some y -> x = y
  | _ -> false

(** A `needs` bound as printed after a function's return type or an interface
    method's type: [" needs ()"], [" needs A.B, C"], or [""] for none.
    Dropping it would silently widen the function (or every impl) to the
    module's needs. *)
let fmt_needs (needs : (name list list * span) option) : string =
  match needs with
  | None -> ""
  | Some ([], _) -> " needs ()"
  | Some (paths, _) ->
    " needs "
    ^ String.concat ", "
        (List.map (fun p -> String.concat "." (List.map (fun (n : name) -> n.txt) p)) paths)

(** A function's `needs` bound, whose entries may carry a scope
    ([fn f() needs IO.FileRead("/srv/")]): printed as written. *)
let fmt_fn_needs (needs : ((name list * string option) list * span) option) : string =
  match needs with
  | None -> ""
  | Some ([], _) -> " needs ()"
  | Some (caps, _) ->
    " needs "
    ^ String.concat ", " (List.map (March_ast.Cap_request.scoped_text ~quote:quote_string) caps)

(** The last source line of [decl]: the furthest end line of any span in it.
    A declaration's own span is not enough: a multi-clause function carries
    only its first clause's span. *)
let decl_end_line decl =
  let best = ref (get_span decl).end_line in
  let rec walk o =
    if Obj.is_block o then begin
      if is_span_obj o then
        (let (sp : span) = Obj.obj o in if sp.end_line > !best then best := sp.end_line)
      else if Obj.tag o < Obj.no_scan_tag then
        for i = 0 to Obj.size o - 1 do walk (Obj.field o i) done
    end
  in
  walk (Obj.repr decl);
  !best

(** The first line in [a..b] holding code, or [b + 1] if none does. *)
let first_code_line a b =
  let info = !cur_info in
  let rec go l =
    if l > b then b + 1
    else if l >= 1 && l < Array.length info.code && info.code.(l) then l
    else go (l + 1)
  in
  go a

(** Copy source lines [a..b] to the output as written, moved to the current
    indentation.  A line that begins inside a string literal or a block
    comment is copied untouched: its leading whitespace is content. *)
let emit_verbatim ctx a b =
  let lines = !cur_lines and info = !cur_info in
  let lead s =
    let n = String.length s in
    let rec go i = if i < n && (s.[i] = ' ' || s.[i] = '\t') then go (i + 1) else i in
    go 0
  in
  let delta = ctx.indent * 2 - lead lines.(a - 1) in
  for l = a to b do
    let s = lines.(l - 1) in
    if info.lit_start.(l) then put ctx s
    else if String.trim s = "" then ()
    else if delta >= 0 then (put ctx (String.make delta ' '); put ctx s)
    else begin
      let k = min (-delta) (lead s) in
      put ctx (String.sub s k (String.length s - k))
    end;
    nl ctx
  done

(** Emit a list of declarations separated by blank lines, flushing comments
    before each one.  [after] is the last line of whatever precedes the list
    (the enclosing [mod ... do] line).

    The printer re-creates a declaration from its AST, which has no comments,
    so a comment inside a declaration (between its first and last line, its
    doc string and attributes included) has nowhere to go.  Such a
    declaration is copied from the source as written instead: unformatted,
    but nothing in it is lost.  A nested module is printed declaration by
    declaration, so only its own comments decide. *)
let rec emit_decls ?(after = 0) ctx decls =
  let arr = Array.of_list decls in
  let n = Array.length arr in
  let prev_end = ref after in
  Array.iteri (fun i decl ->
    let span = get_span decl in
    let last = decl_end_line decl in
    (* The declaration's first line: its doc string or attribute when it has
       one, which the declaration's span does not cover. *)
    let first = min span.start_line (first_code_line (!prev_end + 1) span.start_line) in
    flush_comments_before ctx first;
    let interior =
      ctx.com_idx < Array.length ctx.comments
      && ctx.comments.(ctx.com_idx).com_line <= last
    in
    let shares_line =
      !prev_end >= first
      || (i < n - 1 && (get_span arr.(i + 1)).start_line <= last)
    in
    (match decl with
     | DMod _ -> emit_decl ctx decl
     | _ when interior && not shares_line && Array.length !cur_lines >= last ->
       emit_verbatim ctx first last;
       while ctx.com_idx < Array.length ctx.comments
             && ctx.comments.(ctx.com_idx).com_line <= last do
         ctx.com_idx <- ctx.com_idx + 1
       done
     | _ -> emit_decl ctx decl);
    prev_end := last;
    if i < n - 1 && not (same_compact_run decl arr.(i + 1)) then nl ctx
  ) arr

and emit_decl ctx = function
  | DFn (fn, _) ->
    emit_fn ctx fn

  | DLet (_vis, b, _) ->
    let ty  = match b.bind_ty with None -> "" | Some t -> Printf.sprintf " : %s" (fmt_ty t) in
    let lhs = Printf.sprintf "let %s%s%s" (fmt_lin b.bind_lin) (fmt_let_pat b.bind_pat) ty in
    if should_break (ctx.indent + 1) b.bind_expr then begin
      line ctx (lhs ^ " =");
      indented ctx (fun () -> emit_stmt ctx b.bind_expr)
    end else
      line ctx (Printf.sprintf "%s = %s" lhs (render ctx.indent lv_expr b.bind_expr))

  | DAlwaysLinearType (lin, _, name, params, tdef, _) ->
    (* Format as `always_linear type Name(params) = ...` — always public;
       private variants are the `always_linear opaque type` spelling.  The
       affine twin is spelled `always_affine`. *)
    let kw = match lin with Affine -> "always_affine" | _ -> "always_linear" in
    let tkw = match tdef with
      | TDVariant (_ :: _ as vs) when List.for_all (fun v -> v.var_vis = Private) vs ->
        kw ^ " opaque type"
      | _ -> kw ^ " type" in
    let ps = match params with
      | []  -> ""
      | ps' -> Printf.sprintf "(%s)" (String.concat ", " (List.map (fun n -> n.txt) ps'))
    in
    (* A value parameter of a refinement alias carries its sort. *)
    let ps = match tdef with
      | TDAlias (_, (_ :: _ as values)) ->
        Printf.sprintf "(%s)"
          (String.concat ", "
             (List.map (fun (n : name) ->
                  match List.find_opt (fun ((v : name), _) -> v.txt = n.txt) values with
                  | Some (_, sort) -> Printf.sprintf "%s : %s" n.txt (fmt_ty sort)
                  | None -> n.txt) params))
      | _ -> ps
    in
    (match tdef with
     | TDAlias (ty, _) ->
       line ctx (Printf.sprintf "%s %s%s = %s" tkw name.txt ps (fmt_ty ty))
     | TDVariant variants ->
       let var_str { var_name; var_args; var_vis = _ } =
         match var_args with
         | []  -> variant_name var_name
         | tys -> Printf.sprintf "%s(%s)" (variant_name var_name) (String.concat ", " (List.map fmt_ty tys))  (* a constructor argument takes a bare set *)
       in
       line ctx (Printf.sprintf "%s %s%s = %s" tkw name.txt ps
         (String.concat " | " (List.map var_str variants)))
     | TDRecord fields ->
       let fstrs = List.map (fun f ->
           Printf.sprintf "%s%s : %s" (fmt_lin f.fld_lin) f.fld_name.txt (fmt_ty f.fld_ty)
         ) fields in
       line ctx
         (if fstrs = [] then Printf.sprintf "%s %s%s = {}" tkw name.txt ps
          else Printf.sprintf "%s %s%s = { %s }" tkw name.txt ps (String.concat ", " fstrs))
    )

  (* `resource Name` parses to a variant type with no constructors; printed
     as `type Name = ` it no longer parsed. *)
  | DType (Public, name, [], TDVariant [], _) ->
    line ctx (Printf.sprintf "resource %s" name.txt)

  | DType (vis, name, params, tdef, _) ->
    (* `opaque type` is the only spelling of a public type whose variants are
       private; printed as `type` it silently exported the constructors. *)
    let opaque = match vis, tdef with
      | Public, TDVariant (_ :: _ as vs) -> List.for_all (fun v -> v.var_vis = Private) vs
      | _ -> false
    in
    let tkw = match vis with
      | Public -> if opaque then "opaque type" else "type"
      | Private -> "ptype" in
    let ps = match params with
      | []  -> ""
      | ps' -> Printf.sprintf "(%s)" (String.concat ", " (List.map (fun n -> n.txt) ps'))
    in
    (* A value parameter of a refinement alias carries its sort. *)
    let ps = match tdef with
      | TDAlias (_, (_ :: _ as values)) ->
        Printf.sprintf "(%s)"
          (String.concat ", "
             (List.map (fun (n : name) ->
                  match List.find_opt (fun ((v : name), _) -> v.txt = n.txt) values with
                  | Some (_, sort) -> Printf.sprintf "%s : %s" n.txt (fmt_ty sort)
                  | None -> n.txt) params))
      | _ -> ps
    in
    (match tdef with
     | TDAlias (ty, _) ->
       line ctx (Printf.sprintf "%s %s%s = %s" tkw name.txt ps (fmt_ty ty))

     | TDVariant variants ->
       let var_str { var_name; var_args; var_vis = _ } =
         match var_args with
         | []  -> variant_name var_name
         | tys -> Printf.sprintf "%s(%s)" (variant_name var_name) (String.concat ", " (List.map fmt_ty tys))  (* a constructor argument takes a bare set *)
       in
       let all  = String.concat " | " (List.map var_str variants) in
       let full = Printf.sprintf "%s %s%s = %s" tkw name.txt ps all in
       if String.length full <= 80 then
         line ctx full
       else begin
         line ctx (Printf.sprintf "%s %s%s =" tkw name.txt ps);
         indented ctx (fun () ->
           List.iteri (fun i var ->
             let s = var_str var in
             if i = 0 then line ctx s
             else line ctx ("| " ^ s)
           ) variants
         )
       end

     | TDRecord fields ->
       (* Fields are comma-separated: { x : T, y : T } *)
       let fstrs = List.map (fun f ->
           Printf.sprintf "%s%s : %s" (fmt_lin f.fld_lin) f.fld_name.txt (fmt_ty f.fld_ty)
         ) fields in
       let inline =
         if fstrs = [] then Printf.sprintf "%s %s%s = {}" tkw name.txt ps
         else Printf.sprintf "%s %s%s = { %s }" tkw name.txt ps (String.concat ", " fstrs) in
       if String.length inline <= 80 then
         line ctx inline
       else begin
         line ctx (Printf.sprintf "%s %s%s = {" tkw name.txt ps);
         indented ctx (fun () ->
           let n = List.length fstrs in
           List.iteri (fun i s ->
             if i < n - 1 then line ctx (s ^ ",")
             else line ctx s
           ) fstrs
         );
         line ctx "}"
       end
    )

  | DMod (name, _vis, decls, sp) ->
    line ctx (Printf.sprintf "mod %s do" name.txt);
    nl ctx;
    indented ctx (fun () ->
      emit_decls ~after:sp.start_line ctx decls;
      (* Comments after the last declaration, before the module's `end`. *)
      flush_comments_before ctx sp.end_line);
    if not (ends_blank ctx) then nl ctx;
    line ctx "end"

  | DInterface (iface, _) ->
    let supers = match iface.iface_superclasses with
      | [] -> ""
      | cs ->
        (* An interface's superclasses follow `requires` (an impl's
           constraints follow `when`). *)
        " requires " ^ String.concat ", "
          (List.map (fun (n, tys) ->
             if tys = [] then n.txt
             else Printf.sprintf "%s(%s)" n.txt (fmt_tys tys)) cs)
    in
    line ctx (Printf.sprintf "interface %s(%s)%s do"
      iface.iface_name.txt iface.iface_param.txt supers);
    indented ctx (fun () ->
      List.iter (fun m ->
        match m.md_default with
        | None ->
          line ctx (Printf.sprintf "fn %s : %s%s" m.md_name.txt (fmt_ty m.md_ty)
                      (fmt_needs m.md_needs))
        | Some def ->
          line ctx (Printf.sprintf "fn %s : %s%s do" m.md_name.txt (fmt_ty m.md_ty)
                      (fmt_needs m.md_needs));
          indented ctx (fun () -> emit_body ctx def);
          line ctx "end"
      ) iface.iface_methods;
      (* Laws: `@[lemma] fn name(params) : {Unit | P}`, no body. *)
      List.iter (fun (law : fn_def) ->
        List.iter (fun a -> line ctx (Printf.sprintf "@[%s]" a)) law.fn_attrs;
        let ps = match law.fn_clauses with
          | c :: _ -> String.concat ", " (List.map fmt_fn_param c.fc_params)
          | [] -> "" in
        let ret = match law.fn_ret_ty with Some t -> " : " ^ fmt_ty t | None -> "" in
        line ctx (Printf.sprintf "fn %s(%s)%s" law.fn_name.txt ps ret)
      ) iface.iface_laws
    );
    line ctx "end"

  | DImpl (impl, _) ->
    let cs = match impl.impl_constraints with
      | [] -> ""
      | cs ->
        " when " ^ String.concat ", "
          (List.map (fun (n, tys) ->
             if tys = [] then n.txt
             else Printf.sprintf "%s(%s)" n.txt (fmt_tys tys)) cs)
    in
    line ctx (Printf.sprintf "impl %s(%s)%s do"
      impl.impl_iface.txt (fmt_ty impl.impl_ty) cs);
    indented ctx (fun () ->
      let n = List.length impl.impl_methods in
      List.iteri (fun i (_, fn) ->
        emit_fn ctx fn;
        if i < n - 1 then nl ctx
      ) impl.impl_methods
    );
    line ctx "end"

  | DExtern (ext, _) ->
    line ctx (Printf.sprintf "extern %s : %s do"
      (quote_string ext.ext_lib_name) (fmt_ty ext.ext_cap_ty));
    indented ctx (fun () ->
      List.iter (fun ef ->
        let consumed i =
          match List.nth_opt ef.ef_param_consumed i with Some true -> "consume " | _ -> "" in
        let ps = String.concat ", "
          (List.mapi (fun i (n, t) ->
             Printf.sprintf "%s%s : %s" (consumed i) n.txt (fmt_ty t)) ef.ef_params) in
        let sym = match ef.ef_symbol with
          | Some s -> " = " ^ quote_string s
          | None -> "" in
        (* `blocking` / `raises` change how the binding is called; dropping
           them changed the program. *)
        let mods =
          (if ef.ef_blocking then "blocking " else "")
          ^ (if ef.ef_raises then "raises " else "") in
        line ctx (Printf.sprintf "%sfn %s(%s) : %s%s"
          mods ef.ef_name.txt ps (fmt_ty ef.ef_ret_ty) sym)
      ) ext.ext_fns
    );
    line ctx "end"

  | DUse (u, _) ->
    let path = String.concat "." (List.map (fun n -> n.txt) u.use_path) in
    (match u.use_sel with
     | UseAll      ->
       line ctx (Printf.sprintf "import %s" path)
     | UseNames ns ->
       (* `only: [...]` takes lower-case names; a type or constructor name
          can only be written in the brace form. *)
       let upper (n : name) =
         String.length n.txt > 0
         && (match n.txt.[0] with 'A' .. 'Z' -> true | _ -> false) in
       let names = String.concat ", " (List.map (fun n -> n.txt) ns) in
       if List.exists upper ns
       then line ctx (Printf.sprintf "import %s.{%s}" path names)
       else line ctx (Printf.sprintf "import %s, only: [%s]" path names)
     | UseSingle   ->
       (* `use A` brings in the module name only; `import A` is [UseAll]. *)
       line ctx (Printf.sprintf "use %s" path)
     | UseExcept ns ->
       line ctx (Printf.sprintf "import %s, except: [%s]" path
         (String.concat ", " (List.map (fun n -> n.txt) ns))))

  | DAlias (a, _) ->
    let path = String.concat "." (List.map (fun n -> n.txt) a.alias_path) in
    line ctx (Printf.sprintf "alias %s, as: %s" path a.alias_name.txt)

  | DNeeds (caps, _) ->
    (* The scope must round-trip: dropping it here would make `forge format`
       silently widen a capability.  [Cap_request.scoped_text] prints each
       entry back as written (shared with `main`'s launch request). *)
    let cs = List.map (March_ast.Cap_request.scoped_text ~quote:quote_string) caps in
    line ctx (Printf.sprintf "needs %s" (String.concat ", " cs))

  | DProofCap (name, dict, _) ->
    (* The `with <DictType>` clause must round-trip: dropping it here would
       silently erase a capability's dictionary type on every `--fmt`. *)
    line ctx
      (match dict with
       | None -> Printf.sprintf "proof cap %s" name.txt
       | Some d -> Printf.sprintf "proof cap %s with %s" name.txt d.txt)

  | DOpts (opts, _) ->
    (* The only surface spelling is `cap no_panic` and friends; there is no
       `opts` keyword, so emitting one produced a file that no longer parsed. *)
    List.iter (fun opt -> line ctx (Printf.sprintf "cap %s" opt)) opts

  | DProtocol (name, proto, _) ->
    List.iter (fun a -> line ctx (Printf.sprintf "@[%s]" a)) proto.proto_attrs;
    line ctx (Printf.sprintf "protocol %s do" name.txt);
    indented ctx (fun () ->
      List.iter (emit_proto_step ctx) proto.proto_steps);
    line ctx "end"

  | DActor (_vis, name, actor, _) ->
    (* Every [actor_def] field prints in its surface syntax, in the order the
       grammar takes it: `@invariant(...)`, then the attributes, then the
       body's `state`, `init`, `mailbox`/`migrate` clauses, `supervise`
       block, handlers and `on_stop`.  The visibility is not printed: the
       parser makes every actor [Public].  (These used to be dropped:
       specs/progress/2026-12-05-formatter-actor-decl-round-trip.md.) *)
    Option.iter (fun inv ->
      line ctx (Printf.sprintf "@invariant(%s)" (render ctx.indent lv_expr inv))
    ) actor.actor_invariant;
    if actor.actor_compat <> "full" then
      line ctx (Printf.sprintf "@compat(%s)" actor.actor_compat);
    if actor.actor_remote then line ctx "@[remote]";
    if actor.actor_internal then line ctx "@[stdlib_internal]";
    line ctx (Printf.sprintf "actor %s do" name.txt);
    indented ctx (fun () ->
      (* `state { ... }` is required by the grammar, even when empty. *)
      let fstrs = List.map (fun f ->
          Printf.sprintf "%s%s : %s" (fmt_lin f.fld_lin) f.fld_name.txt (fmt_ty f.fld_ty)
        ) actor.actor_state in
      line ctx (if fstrs = [] then "state {}"
                else Printf.sprintf "state { %s }" (String.concat ", " fstrs));
      nl ctx;
      (if actor.actor_init_params = [] then line ctx "init do"
       else
         line ctx (Printf.sprintf "init(%s) do"
                     (String.concat ", " (List.map fmt_param actor.actor_init_params))));
      indented ctx (fun () -> emit_body ctx actor.actor_init);
      line ctx "end";
      Option.iter (fun (limit, policy) ->
        let p = match policy with
          | 1 -> "drop_new" | 2 -> "drop_old" | 3 -> "block_sender"
          | n -> invalid_arg (Printf.sprintf "format: mailbox policy %d" n) in
        line ctx (Printf.sprintf "mailbox %d %s" limit p)
      ) actor.actor_mailbox;
      Option.iter (fun ((old : name), body) ->
        line ctx (Printf.sprintf "migrate %s -> %s" old.txt (render ctx.indent lv_expr body))
      ) actor.actor_migrate;
      Option.iter (fun (sc : supervise_config) ->
        nl ctx;
        line ctx "supervise do";
        indented ctx (fun () ->
          line ctx (Printf.sprintf "strategy %s"
                      (match sc.sc_strategy with
                       | OneForOne -> "one_for_one" | OneForAll -> "one_for_all"
                       | RestForOne -> "rest_for_one"));
          line ctx (Printf.sprintf "max_restarts %d within %d"
                      sc.sc_max_restarts sc.sc_window_secs);
          if sc.sc_backoff <> default_backoff then
            line ctx (Printf.sprintf "backoff base %d cap %d jitter %d%%"
                        sc.sc_backoff.bo_base_ms sc.sc_backoff.bo_cap_ms
                        sc.sc_backoff.bo_jitter_pct);
          List.iter (fun (f : supervise_field) ->
            let args = match f.sf_init_args with
              | [] -> ""
              | es -> Printf.sprintf "(%s)"
                        (String.concat ", " (List.map (render ctx.indent lv_expr) es)) in
            let restart = match f.sf_restart with
              | Permanent -> "" | Transient -> " restart transient"
              | Temporary -> " restart temporary" in
            let shutdown =
              if f.sf_shutdown = default_shutdown then ""
              else match f.sf_shutdown with
                | ShutdownMs n -> Printf.sprintf " shutdown %d" n
                | ShutdownInfinity -> " shutdown infinity"
                | ShutdownBrutal -> " shutdown brutal" in
            line ctx (Printf.sprintf "%s %s%s%s%s" (fmt_ty f.sf_ty) f.sf_name.txt
                        args restart shutdown)
          ) sc.sc_fields);
        line ctx "end"
      ) actor.actor_supervise;
      List.iter (fun h ->
        nl ctx;
        let ps = String.concat ", " (List.map fmt_param h.ah_params) in
        let ens = match h.ah_ensures with
          | Some e -> " ensures " ^ render ctx.indent lv_expr e
          | None -> "" in
        line ctx (Printf.sprintf "on %s(%s)%s do" h.ah_msg.txt ps ens);
        indented ctx (fun () -> emit_body ctx h.ah_body);
        line ctx "end"
      ) actor.actor_handlers;
      Option.iter (fun h ->
        nl ctx;
        line ctx "on_stop do";
        indented ctx (fun () -> emit_body ctx h.ah_body);
        line ctx "end"
      ) actor.actor_on_stop
    );
    line ctx "end"

  | DSig (name, sig_, _) ->
    line ctx (Printf.sprintf "sig %s do" name.txt);
    indented ctx (fun () ->
      List.iter (fun (n, ps) ->
        (* A sig's type parameters are written bare: `type T a b`. *)
        let pstr = String.concat "" (List.map (fun (p : name) -> " " ^ p.txt) ps) in
        line ctx (Printf.sprintf "type %s%s" n.txt pstr)
      ) sig_.sig_types;
      List.iter (fun (n, ty) ->
        line ctx (Printf.sprintf "fn %s : %s" n.txt (fmt_ty ty))
      ) sig_.sig_fns
    );
    line ctx "end"

  | DApp (app, _) ->
    line ctx (Printf.sprintf "app %s do" app.app_name.txt);
    (* The grammar reads the hooks BEFORE the body (Parser app_decl):
       printed after it, they did not parse. *)
    indented ctx (fun () ->
      (match app.app_on_start with
       | None -> ()
       | Some e ->
         line ctx "on_start do";
         indented ctx (fun () -> emit_body ctx e);
         line ctx "end";
         nl ctx);
      (match app.app_on_stop with
       | None -> ()
       | Some e ->
         line ctx "on_stop do";
         indented ctx (fun () -> emit_body ctx e);
         line ctx "end";
         nl ctx);
      emit_body ctx app.app_body
    );
    line ctx "end"

  | DDeriving (type_name, ifaces, _) ->
    line ctx (Printf.sprintf "derive %s for %s"
      (String.concat ", " (List.map (fun n -> n.txt) ifaces))
      type_name.txt)

  | DSatisfy (ifaces, types, _) ->
    line ctx (Printf.sprintf "satisfy %s for %s"
      (String.concat ", " (List.map (fun n -> n.txt) ifaces))
      (String.concat ", " (List.map (fun n -> n.txt) types)))

  | DTest (tdef, _) ->
    line ctx (Printf.sprintf "test %s do" (quote_string tdef.test_name));
    indented ctx (fun () -> emit_body ctx tdef.test_body);
    line ctx "end"

  | DSetup (body, _) ->
    line ctx "setup do";
    indented ctx (fun () -> emit_body ctx body);
    line ctx "end"

  | DSetupAll (body, _) ->
    line ctx "setup_all do";
    indented ctx (fun () -> emit_body ctx body);
    line ctx "end"

  | DDescribe (name, decls, _) ->
    line ctx (Printf.sprintf "describe %s do" (quote_string name));
    indented ctx (fun () -> List.iter (emit_decl ctx) decls);
    line ctx "end"

  | DTransitions (handle_ty, arms, _) ->
    line ctx (Printf.sprintf "transitions %s do" handle_ty.txt);
    indented ctx (fun () ->
      List.iter (fun (a : transition) ->
        line ctx (Printf.sprintf "%s: %s -> %s via %s"
          a.tr_resource.txt a.tr_from.txt a.tr_to.txt a.tr_via.txt)
      ) arms);
    line ctx "end"

and emit_fn ctx fn =
  let kw  = match fn.fn_vis with Public -> "fn" | Private -> "pfn" in
  (* `ghost fn` is written as a keyword, stored as the attribute "ghost". *)
  let kw  = if List.mem "ghost" fn.fn_attrs then "ghost " ^ kw else kw in
  let ret = match fn.fn_ret_ty with
    | None   -> ""
    (* A set on the result type, or on an arrow it returns, needs
       parentheses: a bare trailing `needs` is the clause. *)
    | Some (TyNeeds _ as t) -> Printf.sprintf " : %s" (fmt_ty_atom t)
    | Some t when right_needs t -> Printf.sprintf " : (%s)" (fmt_ty t)
    | Some t -> Printf.sprintf " : %s" (fmt_ty t)
  in
  (* A per-function `needs` bound rides on the return annotation: printed on
     every clause of a multi-head function, like the return type, which the
     parser's clause merge accepts because the bounds are identical.
     Dropping it would silently widen the function to its module's needs. *)
  (* The clause's capture variables (ocap phase 8c) ride in attributes; they
     print back in the clause, after its capabilities. *)
  let ret =
    match fmt_fn_needs fn.fn_needs, needs_vars_of_attrs fn.fn_attrs with
    | c, [] -> ret ^ c
    | "", vs -> ret ^ " needs " ^ String.concat ", " vs
    | c, vs -> ret ^ c ^ ", " ^ String.concat ", " vs
  in
  (match fn.fn_doc with
   | None -> ()
   | Some doc ->
     (* Always use triple-quoted strings for doc comments.
        Re-escape any `${` sequences so they are not lexed as string
        interpolation when the formatted output is re-parsed.
        Known limitation: doc strings containing triple-quotes will produce
        broken output — acceptable edge case for now. *)
     let escaped =
       let buf = Buffer.create (String.length doc) in
       let n = String.length doc in
       let i = ref 0 in
       while !i < n do
         if !i + 1 < n && doc.[!i] = '$' && doc.[!i+1] = '{' then begin
           Buffer.add_string buf "\\${";
           i := !i + 2
         end else begin
           Buffer.add_char buf doc.[!i];
           incr i
         end
       done;
       Buffer.contents buf
     in
     line ctx (Printf.sprintf "doc \"\"\"%s\"\"\"" escaped)
  );
  (* Compiler attributes (`@[no_warn_recursion]`, …). Dropping these is not a
     cosmetic loss: `@[no_warn_recursion]` suppresses a HARD ERROR, so a
     format-on-save that ate it turned a compiling file into one that no longer
     builds. Emitted for every clause because a multi-head function is printed
     as one `fn` declaration per clause, and the attribute binds to the
     declaration in the grammar (`nonempty_list(fn_attr); fn_decl`). *)
  (* [fn_attr_args] holds the payloads in attribute order, one entry per
     attribute that has one, so the same name may appear twice, or once with
     a payload and once bare.  Each entry is used once, by the first
     attribute of its name still waiting; a lookup by name printed one
     payload on every attribute of that name. *)
  let emit_attrs () =
    let waiting = ref fn.fn_attr_args in
    List.iter
      (fun a ->
        let payload =
          match !waiting with
          | (n, args) :: rest when n = a -> waiting := rest; Some args
          | _ -> None in
        let text =
          match payload with
          (* `@[decreases(e, ...)]`: the payload is expressions, kept apart
             from the name (termination design §2.1). *)
          | Some args ->
            Printf.sprintf "%s(%s)" a
              (String.concat ", " (List.map (render ctx.indent lv_expr) args))
          | None -> (
            (* A one-identifier payload is stored `name:value`; it is
               written `name(value)`. *)
            match String.index_opt a ':' with
            | Some i -> Printf.sprintf "%s(%s)" (String.sub a 0 i) (String.sub a (i + 1) (String.length a - i - 1))
            | None -> a)
        in
        line ctx (Printf.sprintf "@[%s]" text))
      (List.filter (fun a -> a <> "ghost" && needs_vars_of_attrs [ a ] = []) fn.fn_attrs)
  in
  (* `fn f[a : Eq, b : Ord](...)`: the type-variable bounds.  Dropping them
     dropped a constraint the function was checked under.  Printed on every
     clause, like the return type; the parser keeps the first clause's. *)
  let bounds = match fn.fn_bounds with
    | [] -> ""
    | bs ->
      Printf.sprintf "[%s]"
        (String.concat ", "
           (List.map (fun ((n : name), t) -> Printf.sprintf "%s : %s" n.txt (fmt_ty t)) bs))
  in
  match fn.fn_clauses with
  | [] -> ()
  | [clause] ->
    let ps    = String.concat ", " (List.map fmt_fn_param clause.fc_params) in
    let guard = match clause.fc_guard with
      | None   -> ""
      | Some g -> " when " ^ render ctx.indent lv_pipe g
    in
    emit_attrs ();
    line ctx (Printf.sprintf "%s %s%s(%s)%s%s do" kw fn.fn_name.txt bounds ps ret guard);
    indented ctx (fun () -> emit_body ctx clause.fc_body);
    line ctx "end"
  | clauses ->
    (* Multi-clause function: emit each clause as its own fn declaration. *)
    let n = List.length clauses in
    List.iteri (fun i clause ->
      let ps    = String.concat ", " (List.map fmt_fn_param clause.fc_params) in
      let guard = match clause.fc_guard with
        | None   -> ""
        | Some g -> " when " ^ render ctx.indent lv_pipe g
      in
      emit_attrs ();
      line ctx (Printf.sprintf "%s %s%s(%s)%s%s do" kw fn.fn_name.txt bounds ps ret guard);
      indented ctx (fun () -> emit_body ctx clause.fc_body);
      line ctx "end";
      if i < n - 1 then nl ctx
    ) clauses

and emit_proto_step ctx = function
  | ProtoMsg (s, r, t, label) ->
    let prefix = match label with Some l -> l.txt ^ ": " | None -> "" in
    line ctx (Printf.sprintf "%s%s -> %s : %s" prefix s.txt r.txt (fmt_ty t))
  | ProtoLoop (steps, atomic) ->
    line ctx (if atomic then "loop atomic do" else "loop do");
    indented ctx (fun () -> List.iter (emit_proto_step ctx) steps);
    line ctx "end"
  | ProtoStop _ ->
    line ctx "stop"
  | ProtoMayCrash (roles, _) ->
    line ctx (Printf.sprintf "may crash %s" (String.concat ", " (List.map (fun r -> r.txt) roles)))
  | ProtoRoleNeeds (role, caps, _) ->
    line ctx (Printf.sprintf "role %s needs %s" role.txt (String.concat ", " (List.map (fun c -> c.txt) caps)))
  | ProtoCrashOr (inner, crash, _) ->
    (match inner with
     | ProtoMsg (s, r, t, label) ->
       let prefix = match label with Some l -> l.txt ^ ": " | None -> "" in
       line ctx (Printf.sprintf "%s%s -> %s : %s or crash do" prefix s.txt r.txt (fmt_ty t))
     | _ -> emit_proto_step ctx inner; line ctx "or crash do");
    indented ctx (fun () -> List.iter (emit_proto_step ctx) crash);
    line ctx "end"
  | ProtoChoice (role, choices) ->
    line ctx (Printf.sprintf "choose by %s:" role.txt);
    indented ctx (fun () ->
      List.iter (fun (label, steps) ->
        line ctx (Printf.sprintf "%s ->" label.txt);
        indented ctx (fun () -> List.iter (emit_proto_step ctx) steps)
      ) choices
    );
    (* The block's own `end`.  Without it the enclosing loop's `end` closed
       the choice and the protocol's `end` closed the loop, so formatting any
       protocol with a choice produced a program that no longer parsed
       (witness: `--fmt` on specs/lang/types/accept/t105, 2026-09-11). *)
    line ctx "end"

(* ------------------------------------------------------------------ *)
(* Public entry points                                                 *)
(* ------------------------------------------------------------------ *)

(** Format a complete module.
    [src] is the original source text used to extract and re-insert comments. *)
let format_module ?(src = "") m =
  let src = normalize_breaks src in
  let comments, info = scan_source src in
  let ctx = make_ctx comments in
  let saved = (!cur_lines, !cur_info) in
  cur_lines := Array.of_list (String.split_on_char '\n' src);
  cur_info := info;
  Fun.protect ~finally:(fun () ->
      cur_lines := fst saved; cur_info := snd saved) (fun () ->
    let mod_line = m.mod_name.span.start_line in
    (* The module's closing `end`: the last line holding code. *)
    let end_line =
      let rec go l = if l < 1 || info.code.(l) then l else go (l - 1) in
      if src = "" then max_int else go (Array.length info.code - 1)
    in
    (* Comments above `mod` (a file header) stay above it. *)
    flush_comments_before ctx mod_line;
    if ctx.com_idx > 0 && src_blank (mod_line - 1) && not (ends_blank ctx) then nl ctx;
    line ctx (Printf.sprintf "mod %s do" m.mod_name.txt);
    nl ctx;
    indented ctx (fun () ->
      emit_decls ~after:mod_line ctx m.mod_decls;
      (* Comments after the last declaration, before the module's `end`. *)
      flush_comments_before ctx end_line);
    if not (ends_blank ctx) then nl ctx;
    line ctx "end";
    (* Comments after the module (a file trailer). *)
    if ctx.com_idx < Array.length ctx.comments then begin
      if src_blank (end_line + 1) then nl ctx;
      flush_comments_before ctx max_int
    end;
    (* Ensure trailing newline *)
    let result = Buffer.contents ctx.buf in
    if result <> "" && result.[String.length result - 1] <> '\n' then
      result ^ "\n"
    else
      result)

(* ------------------------------------------------------------------ *)
(* Round-trip safety net                                               *)
(* ------------------------------------------------------------------ *)

(** Structural equality of two parsed values (modules, exprs, …) that
    ignores source spans.

    The AST is plain immutable data (variants, records, lists, strings,
    ints, floats), so this walks the two representations in parallel.  A
    [March_ast.Ast.span] is the only five-field record in it whose first field
    is a string and whose other four are immediate ints; two such blocks
    always compare equal, which is what "the same AST shape" means after a
    reformat moves everything around.  Comments are not in the AST, so
    dropping one is not a difference this can see. *)
let equal_modulo_spans (a : 'a) (b : 'a) : bool =
  let is_span = is_span_obj in
  let rec eq a b =
    if Obj.is_int a || Obj.is_int b then a == b
    else if is_span a && is_span b then true
    else
      let ta = Obj.tag a in
      if ta <> Obj.tag b then false
      else if ta = Obj.string_tag then (Obj.obj a : string) = (Obj.obj b : string)
      else if ta = Obj.double_tag then
        Float.equal (Obj.obj a : float) (Obj.obj b : float)
      else if ta >= Obj.no_scan_tag then compare a b = 0
      else begin
        let n = Obj.size a in
        n = Obj.size b
        && (let rec go i = i >= n || (eq (Obj.field a i) (Obj.field b i) && go (i + 1)) in
            go 0)
      end
  in
  eq (Obj.repr a) (Obj.repr b)

(** Parse [src] (from [filename]) and format it.
    Raises the parser's exception on parse failure; see
    [format_source_result] for the reporting form. *)
let format_source ~filename src =
  let lexbuf = Lexing.from_string src in
  lexbuf.Lexing.lex_curr_p <-
    { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = filename };
  let m = March_parser.Parse.module_of_lexbuf lexbuf in
  format_module ~src m

(** [format_source] with a round-trip check, for every caller that writes
    the result over the user's file: [Error msg] when [src] does not parse,
    or when the formatted text does not parse back to the same AST
    ([equal_modulo_spans]).  A formatter bug then refuses to format instead
    of destroying code (#1174, #1175). *)
let rec format_source_checked ~filename src : (string, string) result =
  match March_parser.Parse.module_ ~filename src with
  | Error diags ->
    Error
      (String.concat "\n"
         (List.map (fun d -> March_errors.Errors.render_diagnostic ~src ~filename d) diags))
  | Ok m ->
    let formatted = format_module ~src m in
    Result.map (fun () -> formatted) (verify_format_of ~filename ~src m formatted)

(** [Ok ()] when [formatted], the formatter's output for the source [src],
    parses back to the same AST as [src]; otherwise [Error why], a sentence
    for the user.  Callers that already hold the formatted text (from
    [format_source_result]) use this before writing it anywhere. *)
and verify_format ~filename ~src formatted : (unit, string) result =
  match March_parser.Parse.module_ ~filename src with
  | Error _ -> Error "the input does not parse"
  | Ok m -> verify_format_of ~filename ~src m formatted

and verify_format_of ~filename ~src m formatted =
  match March_parser.Parse.module_ ~filename formatted with
  | Error diags ->
    let first = match diags with
      | d :: _ -> Printf.sprintf " (%s at line %d)" d.March_errors.Errors.message d.span.start_line
      | [] -> ""
    in
    Error (Printf.sprintf "the formatted output does not parse%s" first)
  | Ok m2 ->
    if not (equal_modulo_spans m m2) then
      Error "the formatted output parses to a different program"
    else
      (* Comments are not in the AST, so the check above cannot see one go
         missing.  Every comment of the input must come out, in order. *)
      let texts s = List.map (fun c -> String.trim c.com_text) (extract_comments s) in
      let before = texts src and after = texts formatted in
      if before = after then Ok ()
      else
        let rec first_lost = function
          | x :: xs, y :: ys when x = y -> first_lost (xs, ys)
          | x :: _, _ -> Some x
          | [], _ -> None
        in
        Error
          (match first_lost (before, after) with
           | Some c ->
             let c = if String.length c > 60 then String.sub c 0 60 ^ "..." else c in
             Printf.sprintf "the formatted output drops or moves a comment (%s)" c
           | None -> "the formatted output adds a comment")

(** [format_source] for callers that report the failure: a source that does
    not parse yields its diagnostics instead of an exception.  [stuck] is
    passed to {!March_parser.Parse.module_}. *)
let format_source_result ~filename ?stuck src =
  Result.map (format_module ~src)
    (March_parser.Parse.module_ ~filename ?stuck src)

(* Wire the refinement-predicate formatter now that [expr_inline] is in scope. *)
let () = fmt_pred_ref := expr_inline
