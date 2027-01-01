(* Tests for the contextual-escaping table parser (lib/ctxesc).

   The .tbl file at specs/security/html-contexts.tbl is the source of truth for
   ~H's escaping decisions; these tests pin the parser that reads it. See
   specs/security/README.md for the format and
   specs/plans/2026-08-05-contextual-autoescaping.md for the plan. *)

module C = March_ctxesc.Context
module P = March_ctxesc.Tbl_parse
module A = March_ctxesc.Automaton

(* The repo has no `astring`; substring checks use a local helper, matching the
   convention in test_compiler.ml. *)
let contains_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  m = 0 || go 0

let with_tbl body contents =
  let tmp = Filename.temp_file "ctxesc" ".tbl" in
  let oc = open_out tmp in
  output_string oc contents;
  close_out oc;
  let r = body tmp in
  Sys.remove tmp;
  r

let parse_ok contents =
  with_tbl (fun f -> P.parse_file f) contents |> function
  | Ok t -> t
  | Error e -> Alcotest.failf "expected parse to succeed, got: %s" e

let parse_err contents =
  with_tbl (fun f -> P.parse_file f) contents |> function
  | Ok _ -> Alcotest.fail "expected parse to fail, but it succeeded"
  | Error e -> e

(* ── Basic shape ──────────────────────────────────────────────────────── *)

let test_parses_a_minimal_transition () =
  let t =
    parse_ok
      "# a comment\n\n[transitions]\npcdata,*,*,* | lit:\"<\" |  | tagname,=,=,= |\n"
  in
  Alcotest.(check int) "one row" 1 (List.length t.P.transitions);
  let r = List.hd t.P.transitions in
  Alcotest.(check bool) "literal pattern" true (r.P.pat = P.PLit "<")

let test_parses_classification_sections () =
  let t =
    parse_ok
      "[tags]\nscript | script\n* | normal\n\n\
       [attrs]\non* | script\nhref | url\n* | normal\n\n[transitions]\n"
  in
  Alcotest.(check int) "two tag rules" 2 (List.length t.P.tags);
  Alcotest.(check int) "three attr rules" 3 (List.length t.P.attrs)

(* ── Patterns ─────────────────────────────────────────────────────────── *)

let pat_of src =
  let t = parse_ok ("[transitions]\npcdata,*,*,* | " ^ src ^ " |  | =,=,=,= |\n") in
  (List.hd t.P.transitions).P.pat

let test_pattern_vocabulary () =
  Alcotest.(check bool) "lit"   true (pat_of "lit:\"<!--\"" = P.PLit "<!--");
  Alcotest.(check bool) "ilit"  true (pat_of "ilit:\"</SCRIPT\"" = P.PILit "</script");
  Alcotest.(check bool) "interp" true (pat_of "interp" = P.PInterp);
  Alcotest.(check bool) "any"   true (pat_of "any" = P.PAny);
  Alcotest.(check bool) "name"  true (pat_of "name" = P.PName);
  Alcotest.(check bool) "tag"   true (pat_of "tag" = P.PTag);
  Alcotest.(check bool) "until" true (pat_of "until:\"-->\"" = P.PUntil "-->");
  (match pat_of "cls:[a-c]" with
   | P.PClass cs -> Alcotest.(check (list char)) "cls range" ['a'; 'b'; 'c'] cs
   | _ -> Alcotest.fail "expected PClass");
  (match pat_of "cls+:[ \\t]" with
   | P.PClassPlus cs -> Alcotest.(check (list char)) "cls+ escapes" [' '; '\t'] cs
   | _ -> Alcotest.fail "expected PClassPlus")

(* ── Context patterns ─────────────────────────────────────────────────── *)

let test_wildcard_and_unchanged_contexts () =
  let t =
    parse_ok
      "[transitions]\npcdata,*,*,* | any |  | tagname,=,=,double |\n"
  in
  let r = List.hd t.P.transitions in
  Alcotest.(check bool) "from state is concrete" true
    (r.P.from_pat.P.f_state = Some C.Pcdata);
  Alcotest.(check bool) "from element is wildcard" true
    (r.P.from_pat.P.f_element = None);
  Alcotest.(check bool) "succ state is set" true
    (r.P.succ.P.s_state = Some C.Tagname);
  Alcotest.(check bool) "succ element is unchanged" true
    (r.P.succ.P.s_element = None);
  Alcotest.(check bool) "succ delim is set" true
    (r.P.succ.P.s_delim = Some C.DlDouble)

let test_substitution_and_diagnostic_are_read () =
  let t =
    parse_ok
      "[transitions]\n\
       beforeattrvalue,*,*,* | interp | \"\\\"\" | attrvalue,=,=,doublesubst |\n\
       beforeattrname,*,*,* | interp |  | =,=,=,= | Cannot interpolate an attribute name\n"
  in
  match t.P.transitions with
  | [ subst_row; diag_row ] ->
    Alcotest.(check (option string)) "substitution" (Some "\"") subst_row.P.subst;
    Alcotest.(check (option string)) "no diagnostic" None subst_row.P.diag;
    Alcotest.(check (option string)) "diagnostic"
      (Some "Cannot interpolate an attribute name") diag_row.P.diag
  | _ -> Alcotest.fail "expected exactly two rows"

(* ── Rejection: a typo must never be silently dropped ─────────────────── *)

let test_rejects_unknown_state () =
  let e =
    parse_err "[transitions]\nnotastate,*,*,* | any |  | pcdata,=,=,= |\n"
  in
  Alcotest.(check bool) "names the bad token" true (contains_sub e "notastate");
  Alcotest.(check bool) "names the line" true (contains_sub e "line 2")

let test_rejects_unknown_pattern () =
  let e = parse_err "[transitions]\npcdata,*,*,* | regex:\".*\" |  | =,=,=,= |\n" in
  Alcotest.(check bool) "names the bad pattern" true (contains_sub e "regex")

let test_rejects_unknown_class_name () =
  let e = parse_err "[attrs]\nhref | notaclass\n" in
  Alcotest.(check bool) "names the bad class" true (contains_sub e "notaclass")

let test_rejects_wrong_field_count () =
  let e = parse_err "[transitions]\npcdata,*,*,* | any |  | =,=,=,=\n" in
  Alcotest.(check bool) "explains the arity" true (contains_sub e "5 fields")

let test_rejects_row_outside_a_section () =
  let e = parse_err "pcdata,*,*,* | any |  | =,=,=,= |\n" in
  Alcotest.(check bool) "mentions the section" true (contains_sub e "section")

(* ── The real table must load ─────────────────────────────────────────── *)

let test_shipped_table_parses () =
  (* Runners are invoked both from the repo root (scripts/run-tests.sh) and
     from _build/default/test (dune runtest), so try both. *)
  let candidates =
    [ "specs/security/html-contexts.tbl";
      "../../specs/security/html-contexts.tbl";
      "../../../specs/security/html-contexts.tbl" ] in
  let path =
    match List.find_opt Sys.file_exists candidates with
    | Some p -> p
    | None ->
      Alcotest.failf "shipped table not found (cwd %s; tried %s)" (Sys.getcwd ())
        (String.concat ", " candidates)
  in
  match P.parse_file path with
  | Error e -> Alcotest.failf "shipped table failed to parse: %s" e
  | Ok t ->
    Alcotest.(check bool) "has transitions" true (List.length t.P.transitions > 20);
    Alcotest.(check bool) "has tag rules" true (t.P.tags <> []);
    Alcotest.(check bool) "has attr rules" true (t.P.attrs <> []);
    (* Every state must be reachable as a source, or a row is dead. *)
    let sources =
      List.filter_map (fun r -> r.P.from_pat.P.f_state) t.P.transitions in
    List.iter
      (fun st ->
         Alcotest.(check bool)
           (Printf.sprintf "state %s appears as a source" (C.state_name st))
           true
           (List.mem st sources))
      C.all_states


(* ── The automaton ────────────────────────────────────────────────────────
   These exercise the SHIPPED table, not a fixture: Task 1 only proved the
   table parses, and a table that parses can still be wrong. *)

let table = lazy (
  let candidates =
    [ "specs/security/html-contexts.tbl";
      "../../specs/security/html-contexts.tbl";
      "../../../specs/security/html-contexts.tbl" ] in
  match List.find_opt Sys.file_exists candidates with
  | None -> Alcotest.failf "shipped table not found (cwd %s)" (Sys.getcwd ())
  | Some p ->
    (match P.parse_file p with
     | Ok t -> A.compile t
     | Error e -> Alcotest.failf "shipped table failed to parse: %s" e))

let walk src =
  match A.consume_literal (Lazy.force table) C.initial src with
  | Ok o -> o
  | Error (m, off) -> Alcotest.failf "unexpected error at byte %d: %s" off m

let ctx_after src = (walk src).A.ctx

let esc_after src =
  match A.consume_interp (Lazy.force table) (ctx_after src) with
  | Ok (e, _, _) -> e
  | Error d -> Alcotest.failf "unexpected reject: %s" d

let reject_after src =
  match A.consume_interp (Lazy.force table) (ctx_after src) with
  | Ok _ -> Alcotest.failf "expected a rejection after %S" src
  | Error d -> d

let escaper = Alcotest.testable
    (fun ppf e -> Format.pp_print_string ppf (C.escaper_name e)) ( = )

let test_pcdata_stays_pcdata () =
  Alcotest.(check bool) "plain text" true ((ctx_after "hello world").C.state = C.Pcdata);
  Alcotest.check escaper "html escaper" C.EscHtml (esc_after "<p>")

let test_enters_double_quoted_url_attr () =
  let c = ctx_after "<a href=\"" in
  Alcotest.(check bool) "in attr value" true (c.C.state = C.Attrvalue);
  Alcotest.(check bool) "double delim" true (c.C.delim = C.DlDouble);
  Alcotest.(check bool) "url attr" true (c.C.attr = C.AtUrl)

let test_url_start_vs_mid () =
  (* href="${u}" is the WHOLE url -> scheme allowlist *)
  Alcotest.check escaper "whole-url at start" C.EscUrlWhole (esc_after "<a href=\"");
  (* href="/x?q=${q}" is a component -> percent-encode *)
  Alcotest.check escaper "component mid-value" C.EscUrlComponent
    (esc_after "<a href=\"/search?q=")

(* A <script> body has TWO positions and they take different escapers.
   This test used to assert `<script>var x = ` -> EscJsString, which is the
   2026-08-20 vulnerability written down as an expectation: the JS STRING
   escaper only makes a value unable to END a string literal, and at an
   expression position there is no literal to end -- so
   `alert(document.cookie)`, which contains not one character that escaper
   touches, rendered as live code. The corpus at the bottom of this file
   asserts what actually comes out. *)
let test_script_body_is_js () =
  let c = ctx_after "<script>" in
  Alcotest.(check bool) "script element" true (c.C.element = C.ElScript);
  Alcotest.(check bool) "rcdata" true (c.C.state = C.Rcdata);
  Alcotest.check escaper "expression position is NOT the string escaper"
    C.EscJsExpr (esc_after "<script>var x = ");
  Alcotest.check escaper "inside a double-quoted JS string"
    C.EscJsString (esc_after "<script>var x = \"");
  Alcotest.check escaper "inside a single-quoted JS string"
    C.EscJsString (esc_after "<script>var x = 'a");
  (* ...and the walk comes back out of the literal again. *)
  Alcotest.check escaper "after the string closes, expression position again"
    C.EscJsExpr (esc_after "<script>var x = \"s\"; var y = ")

(* The JS position tracker exists to keep ONE invariant: the walk must never
   land inside a string literal when the hole is really in open code. Every
   construct below can carry a stray quote, and each would otherwise leave the
   quote count off by one and hand the next hole the string escaper -- the
   exact shape of the original bug, reached by a different route. *)
let test_stray_quotes_do_not_desynchronise_the_js_tracker () =
  let expr what src =
    Alcotest.check escaper what C.EscJsExpr (esc_after src) in
  expr "an apostrophe in a line comment"
    "<script>// don't do this\nvar x = ";
  expr "an apostrophe in a block comment"
    "<script>/* don't do this */ var x = ";
  expr "a quote inside a regex literal"
    "<script>var r = /'/; var x = ";
  expr "an apostrophe inside a template literal"
    "<script>var s = `it's here`; var x = ";
  expr "a quote inside a comment in an event handler"
    "<a onclick=\"// don't\nn = ";
  (* An escaped quote does not close the literal it sits in, so the hole after
     it is still a string position and not expression position. *)
  Alcotest.check escaper "an escaped quote does not end the string"
    C.EscJsString (esc_after "<script>var x = \"a\\\"b")

let test_style_body_is_css () =
  Alcotest.check escaper "css escaper" C.EscCssDecl (esc_after "<style>a{color:")

let test_textarea_body_is_html () =
  Alcotest.check escaper "html in textarea" C.EscHtml (esc_after "<textarea>")

let test_close_tag_leaves_raw_text () =
  let c = ctx_after "<script>var x = 1;</script>" in
  Alcotest.(check bool) "back to pcdata" true (c.C.state = C.Pcdata);
  Alcotest.(check bool) "element cleared" true (c.C.element = C.ElNormal)

let test_close_tag_is_case_insensitive () =
  let c = ctx_after "<script>x</SCRIPT>" in
  Alcotest.(check bool) "uppercase close still exits" true (c.C.element = C.ElNormal)

let test_unrelated_close_tag_stays_in_script () =
  let c = ctx_after "<script>var s = \"</b>\";" in
  Alcotest.(check bool) "still in script" true (c.C.element = C.ElScript)

let test_event_handler_attr_is_js () =
  (* Same two positions as a script body. The JS string delimiter is implied by
     the HTML one: inside a double-quoted attribute a raw double quote ends the
     ATTRIBUTE, so the only JS string it can hold is a single-quoted one. *)
  Alcotest.check escaper "onclick at expression position"
    C.EscJsExpr (esc_after "<a onclick=\"");
  Alcotest.check escaper "onclick inside a JS string"
    C.EscJsString (esc_after "<a onclick=\"f('");
  Alcotest.check escaper "onclick back at expression position"
    C.EscJsExpr (esc_after "<a onclick=\"f('x'); g(")

let test_style_attr_is_css () =
  (* A style attribute alternates between two positions and the escapers differ:
     at the start (or after a `;`) a hole is a DECLARATION list; after a `:` it
     is a VALUE. Both shapes occur in forgepm, which is what forced the split --
     an escaper that rejected `var()` and destroyed `a:b;c:d` broke real
     templates. *)
  Alcotest.check escaper "start of style attr is a declaration list"
    C.EscCssDecl (esc_after "<div style=\"");
  Alcotest.check escaper "after a colon is a value"
    C.EscCssValue (esc_after "<div style=\"color:");
  Alcotest.check escaper "after a semicolon is a declaration list again"
    C.EscCssDecl (esc_after "<div style=\"color:red;")

let test_plain_attr_is_attr_escaper () =
  Alcotest.check escaper "class is attr" C.EscAttr (esc_after "<div class=\"")

let test_unquoted_attr_gets_substituted_quote () =
  match A.consume_interp (Lazy.force table) (ctx_after "<div class=") with
  | Error d -> Alcotest.failf "unexpected reject: %s" d
  | Ok (_, subst, c') ->
    Alcotest.(check string) "opening quote substituted" "\"" subst;
    Alcotest.(check bool) "delim marked substituted" true (c'.C.delim = C.DlDoubleSubst)

let test_substituted_quote_is_closed () =
  (* the automaton emits the closing quote the source text never had *)
  let o = walk "<div class=" in
  let after_hole =
    match A.consume_interp (Lazy.force table) o.A.ctx with
    | Ok (_, _, c) -> c
    | Error d -> Alcotest.failf "unexpected reject: %s" d in
  match A.consume_literal (Lazy.force table) after_hole ">x" with
  | Error (m, _) -> Alcotest.failf "unexpected error: %s" m
  | Ok o2 ->
    Alcotest.(check string) "closing quote emitted" "\">x" o2.A.emit

let test_rejected_positions () =
  (* Positions where no escaping can make an interpolation safe. Each must
     reject, and each must say something useful -- a bare "not allowed" would
     leave the author with nowhere to go.

     The last six landed with the 2026-08-20 fix. Rejecting is the honest
     answer wherever an escaper would have to guarantee something it cannot:
     `srcdoc` is HTML-decoded and then parsed as a document, so attribute
     escaping is undone before the markup is read; `srcset` is a candidate
     LIST, so a single-URL scheme check validates only the first entry; and the
     three JS sub-positions each contain a character no escaper here escapes
     (`/` ends a regex, a backtick ends a template literal and `${` opens a
     substitution, and a comment hides the value until it stops being a
     comment). The single-quoted handler is different again -- the escaper
     WOULD be safe, but its own delimiters would end the attribute. *)
  List.iter
    (fun src ->
       let d = reject_after src in
       Alcotest.(check bool)
         (Printf.sprintf "rejection after %S is explained" src) true
         (String.length d > 20))
    [ "<div "; "<"; "<!-- ";
      "<iframe srcdoc=\"";
      "<img srcset=\"";
      "<script>// note ";
      "<script>/* note ";
      "<script>var r = /";
      "<script>var s = `";
      "<a onclick='n = " ]

(* Each rejection must name the construct it is refusing, not merely refuse.
   A message that says only "not allowed here" leaves the author guessing which
   of the several JS positions they are in. *)
let test_rejections_name_the_construct () =
  List.iter
    (fun (src, needle) ->
       let d = reject_after src in
       Alcotest.(check bool)
         (Printf.sprintf "rejection after %S mentions %S (got: %s)" src needle d)
         true (contains_sub (String.lowercase_ascii d) needle))
    [ "<iframe srcdoc=\"",  "srcdoc";
      "<img srcset=\"",     "srcset";
      "<script>// note ",   "comment";
      "<script>var r = /",  "regular-expression";
      "<script>var s = `",  "template literal";
      "<a onclick='n = ",   "single-quoted" ]

let test_terminal_validity () =
  Alcotest.(check bool) "balanced template is a valid end state" true
    (A.is_valid_terminal (ctx_after "<p>hello</p>"));
  Alcotest.(check bool) "open tag is not" false
    (A.is_valid_terminal (ctx_after "<div"));
  Alcotest.(check bool) "open attribute is not" false
    (A.is_valid_terminal (ctx_after "<div class=\"x"));
  Alcotest.(check bool) "unclosed script is not" false
    (A.is_valid_terminal (ctx_after "<script>var x = 1;"));
  Alcotest.(check bool) "unclosed comment is not" false
    (A.is_valid_terminal (ctx_after "<!-- hi"))

let test_literal_is_emitted_unchanged_when_no_substitution () =
  let o = walk "<p>hello &amp; goodbye</p>" in
  Alcotest.(check string) "emit is verbatim" "<p>hello &amp; goodbye</p>" o.A.emit

(* ── Rendered-output attack corpus ────────────────────────────────────────
   THE COVERAGE CLASS THIS FILE WAS MISSING, and the reason the 2026-08-20
   `~H` vulnerability shipped past a green suite.

   Everything above asserts which escaper gets CHOSEN. The leaf escapers are
   separately and adversarially tested in test/test_ctx_escape.c (~100 checks
   with real payloads). Both layers were green while
   `<script>var x = ${p}</script>` rendered `alert(document.cookie)` as live
   code, because nothing anywhere put an attack string through a template and
   looked at what came out: the escaper WAS the one the table named, and it DID
   escape exactly what it promised to. The defect was the pairing.

   So these tests render. `render` is the desugar's loop
   (lib/desugar/desugar.ml, the third pass) reduced to one hole: walk the
   literal before it, take the escaper the context implies, apply it, walk the
   literal after. What it returns is what a browser would receive. *)

module E = March_ctxesc.Escape

type rendered = {
  out : string;         (** the whole template as a browser would see it *)
  hole : string;        (** just the escaped value *)
  at : C.t;             (** the context the hole sits in *)
  esc : C.escaper;      (** the escaper the context chose for it *)
}

let render ~before ~after value =
  let tbl = Lazy.force table in
  match A.consume_literal tbl C.initial before with
  | Error (m, off) ->
    Alcotest.failf "prefix %S failed to walk at byte %d: %s" before off m
  | Ok pre ->
    (match A.consume_interp tbl pre.A.ctx with
     | Error d -> Alcotest.failf "template %S${}%S was rejected: %s" before after d
     | Ok (esc, subst, ctx') ->
       let hole = E.apply esc value in
       (match A.consume_literal tbl ctx' after with
        | Error (m, _) -> Alcotest.failf "suffix %S failed to walk: %s" after m
        | Ok post ->
          { out = pre.A.emit ^ subst ^ hole ^ post.A.emit; hole; at = ctx'; esc }))

(* Payloads. The first block is the probe from the P0 report; the rest are the
   styles already proven against the leaf escapers in test_ctx_escape.c, moved
   up a layer so they are exercised through a template rather than against an
   escaper chosen by hand. *)
let attack_payloads =
  [ "alert(document.cookie)";
    "javascript:alert(1)";
    "JaVaScRiPt:alert(1)";
    "java\tscript:alert(1)";
    "\001javascript:alert(1)";
    "  javascript:alert(1)";
    "data:text/html,<script>alert(1)</script>";
    "</script><script>alert(1)</script>";
    "<img src=x onerror=alert(1)>";
    "\" onerror=\"alert(1)";
    "' onerror='alert(1)";
    "` onerror=alert(1) `";
    "\xe2\x80\xa8alert(1)";                     (* U+2028: a JS line break *)
    "\xe2\x80\xa9alert(1)";                     (* U+2029 *)
    "');alert(1);//";
    "\");alert(1);//";
    "-->" ]

(* Every position a hole is ALLOWED in, one per escaper and per sub-position.
   Adding a context here immediately subjects it to every payload above. *)
let accepting_contexts =
  [ "element content",       "<div>",                          "</div>";
    "textarea body",         "<textarea>",                     "</textarea>";
    "title body",            "<title>",                        "</title>";
    "plain attribute",       "<div class=\"",                  "\">x</div>";
    "single-quoted attr",    "<div class='",                   "'>x</div>";
    "unquoted attribute",    "<div class=",                    ">x</div>";
    "start of href",         "<a href=\"",                     "\">x</a>";
    "mid href",              "<a href=\"/s?q=",                "\">x</a>";
    "xlink:href",            "<a xlink:href=\"",               "\">x</a>";
    "object data",           "<object data=\"",                "\"></object>";
    "ping",                  "<a ping=\"",                     "\">x</a>";
    "manifest",              "<html manifest=\"",              "\"></html>";
    "longdesc",              "<img longdesc=\"",               "\">x";
    "style declaration",     "<div style=\"",                  "\">x</div>";
    "style value",           "<div style=\"color:",            "\">x</div>";
    "css url()",             "<div style=\"background:url(",   ")\">x</div>";
    "style body",            "<style>a{color:",                "}</style>";
    "script expression",     "<script>var x = ",               ";</script>";
    "script JS string",      "<script>var x = \"",             "\";</script>";
    "handler expression",    "<button onclick=\"n = ",         "\">x</button>";
    "handler JS string",     "<button onclick=\"f('",          "')\">x</button>" ]

(* INVARIANT 1 -- no escaped value ever emits a byte that could open a tag or
   close an attribute. This holds for EVERY escaper without exception, which is
   what makes it worth asserting as one sweep: `<`/`>` are entity-encoded,
   percent-encoded, hex-escaped or \u-escaped depending on the language, and
   the quote characters likewise. The JS-expression escaper is the one that
   contributes raw quotes, and only its own two delimiters (invariant 4). *)
let test_no_payload_emits_structural_bytes () =
  List.iter
    (fun (name, before, after) ->
       List.iter
         (fun payload ->
            let r = render ~before ~after payload in
            let bad c what =
              if String.contains r.hole c then
                Alcotest.failf
                  "%s: payload %S emitted a raw %s\n  hole: %s\n  full: %s"
                  name payload what r.hole r.out
            in
            bad '<' "left angle bracket";
            bad '>' "right angle bracket";
            bad '"' "double quote";
            (* The JS-expression escaper supplies its own single quotes -- that
               is the whole mechanism, and invariant 4 checks it separately.
               Every other escaper must emit none at all. *)
            if r.esc <> C.EscJsExpr then bad '\'' "single quote")
         attack_payloads)
    accepting_contexts

(* INVARIANT 2 -- the paper's soundness property, checked on real output: an
   interpolated value cannot move the parser out of the context the compiler
   proved it was in. Re-walk the ESCAPED value from the context the automaton
   predicted and require the state, element and delimiter to come back
   unchanged. (The `attr` sub-position may legitimately advance -- `url` demotes
   to `urlmid` after a literal byte, a CSS `:` moves declaration to value
   position -- that is the automaton's own bookkeeping, not an escape.) *)
let test_no_payload_moves_the_parser () =
  List.iter
    (fun (name, before, after) ->
       List.iter
         (fun payload ->
            let r = render ~before ~after payload in
            (* `doublesubst` means "unquoted in the SOURCE, and the automaton
               has already emitted a quote". The hole below is output, not
               source, so it sits in a genuinely double-quoted attribute and
               must be re-walked as one -- otherwise a tab in the value looks
               like the end of an unquoted attribute that no longer exists. *)
            let start =
              if r.at.C.delim = C.DlDoubleSubst then
                { r.at with C.delim = C.DlDouble }
              else r.at in
            (* The URL scheme positions reject a template-written `:` while a
               hole may be spelling the scheme. That is a rule about the
               TEMPLATE's literals; the escaped value's own colon (in
               `about:invalid#zSoyz`, say) has already been scheme-checked.
               Re-walk it as settled URL text: this invariant is about state,
               element and delimiter, which the attr does not affect. *)
            let start =
              match start.C.attr with
              | C.AtUrlScheme | C.AtUrlSchemeHole | C.AtUrlSchemeHoleMid ->
                { start with C.attr = C.AtUrlMid }
              (* The same rule for CSS url() (2026-10-11). *)
              | C.AtCssUrl | C.AtCssUrlScheme | C.AtCssUrlHole ->
                { start with C.attr = C.AtCssUrlMid }
              | _ -> start in
            match A.consume_literal (Lazy.force table) start r.hole with
            | Error (m, _) ->
              Alcotest.failf "%s: escaped payload %S does not re-parse: %s"
                name payload m
            | Ok o ->
              let same field a b =
                if a <> b then
                  Alcotest.failf
                    "%s: payload %S changed the %s of its context\n  hole: %s"
                    name payload field r.hole
              in
              same "state" o.A.ctx.C.state start.C.state;
              same "element" o.A.ctx.C.element start.C.element;
              same "delimiter" o.A.ctx.C.delim start.C.delim)
         attack_payloads)
    accepting_contexts

(* INVARIANT 3 -- the rendered document is still well-formed. A payload that
   left the template ending mid-tag would splice into whatever the caller
   concatenates next, which is the composition hazard the terminal check
   exists to stop. *)
let test_rendered_output_is_still_well_formed () =
  List.iter
    (fun (name, before, after) ->
       List.iter
         (fun payload ->
            let r = render ~before ~after payload in
            match A.consume_literal (Lazy.force table) C.initial r.out with
            | Error (m, _) ->
              Alcotest.failf "%s: rendered output does not re-parse: %s\n  %s"
                name m r.out
            | Ok o ->
              if not (A.is_valid_terminal o.A.ctx) then
                Alcotest.failf
                  "%s: payload %S left the document in a bad terminal state \
                   (%s)\n  %s"
                  name payload (C.describe o.A.ctx) r.out)
         attack_payloads)
    accepting_contexts

(* INVARIANT 4 -- a hole at a JS EXPRESSION position is rendered as exactly one
   string literal, so it is data and not code. This is the assertion that
   fails against the pre-fix tree: the old escaper returned the payload with
   no delimiters at all, so `alert(document.cookie)` was an expression. *)
let test_js_expression_holes_are_inert_literals () =
  let js_expr_contexts =
    [ "script expression",  "<script>var x = ",       ";</script>";
      "handler expression", "<button onclick=\"n = ", "\">x</button>";
      "unquoted handler",   "<button onclick=",       ">x</button>" ] in
  List.iter
    (fun (name, before, after) ->
       List.iter
         (fun payload ->
            let r = render ~before ~after payload in
            let n = String.length r.hole in
            if n < 2 || r.hole.[0] <> '\'' || r.hole.[n - 1] <> '\'' then
              Alcotest.failf
                "%s: payload %S was not wrapped in a JS string literal\n  %s"
                name payload r.hole;
            (* ...and nothing inside it can end that literal. *)
            let body = String.sub r.hole 1 (n - 2) in
            if String.contains body '\'' then
              Alcotest.failf
                "%s: payload %S left a raw quote inside the literal\n  %s"
                name payload r.hole)
         attack_payloads)
    js_expr_contexts

(* The rows of the P0 report, asserted as exact output. Every one of these was
   a different string before the fix; four of them executed. Exact expectations
   rather than "does not contain" because the useful review artifact is the
   diff -- a regression in either direction shows up as a readable change. *)
let test_reported_rows_render_as_expected () =
  let row what ~before ~after value want =
    let r = render ~before ~after value in
    Alcotest.(check string) what want r.out
  in
  (* 1. was: <script>var x = alert(document.cookie);</script>  -- EXECUTED *)
  row "script expression is a string, not a call"
    ~before:"<script>var x = " ~after:";</script>" "alert(document.cookie)"
    "<script>var x = 'alert(document.cookie)';</script>";
  (* 2. was: onclick="n = alert(document.cookie)"  -- EXECUTED *)
  row "event handler is a string, not a call"
    ~before:"<button onclick=\"n = " ~after:"\">x</button>"
    "alert(document.cookie)"
    "<button onclick=\"n = 'alert(document.cookie)'\">x</button>";
  (* 3. unchanged by the fix, and must stay that way. *)
  row "a hole inside a JS string is still just escaped"
    ~before:"<script>var x = \"" ~after:"\";</script>" "hello"
    "<script>var x = \"hello\";</script>";
  (* 4. unchanged by the fix. *)
  row "href keeps the scheme allowlist"
    ~before:"<a href=\"" ~after:"\">x</a>" "javascript:alert(1)"
    "<a href=\"about:invalid#zSoyz\">x</a>";
  (* 5-7. were: passed through verbatim -- xlink:href and data EXECUTED. *)
  row "xlink:href is a URL attribute"
    ~before:"<a xlink:href=\"" ~after:"\">x</a>" "javascript:alert(1)"
    "<a xlink:href=\"about:invalid#zSoyz\">x</a>";
  row "object data is a URL attribute"
    ~before:"<object data=\"" ~after:"\"></object>" "javascript:alert(1)"
    "<object data=\"about:invalid#zSoyz\"></object>";
  row "ping is a URL attribute"
    ~before:"<a ping=\"" ~after:"\">x</a>" "javascript:alert(1)"
    "<a ping=\"about:invalid#zSoyz\">x</a>";
  (* `data` must be an EXACT match: data-* attributes are not URLs and must
     keep the ordinary attribute escaper. *)
  row "data-* is not a URL attribute"
    ~before:"<div data-x=\"" ~after:"\">y</div>" "javascript:alert(1)"
    "<div data-x=\"javascript:alert(1)\">y</div>";
  (* 9. unchanged by the fix. *)
  row "element content is entity-encoded"
    ~before:"<div>" ~after:"</div>" "<img src=x onerror=alert(1)>"
    "<div>&lt;img src=x onerror=alert(1)&gt;</div>";
  (* 10. the honest-input direction of the same defect: this used to render
     `var y = 1 < 2 ...`, a JS syntax error. It is a string now -- not
     arithmetic, but valid JS carrying the text the author wrote. *)
  row "honest arithmetic renders as valid JS"
    ~before:"<script>var y = " ~after:";</script>" "1 < 2 && 3 > 2"
    "<script>var y = '1 \\u003c 2 \\u0026\\u0026 3 \\u003e 2';</script>"

(* The eight rows of the report that must not compile at all. *)
let test_reported_rows_that_must_not_compile () =
  List.iter
    (fun (what, before) ->
       ignore (reject_after before);
       Alcotest.(check bool) what true true)
    [ "srcdoc is rejected rather than entity-escaped", "<iframe srcdoc=\"";
      "srcset is rejected rather than half-validated", "<img srcset=\"" ]

(* ── URL scheme sub-automaton ─────────────────────────────────────────────
   Before 2026-10-11 a URL attribute had two positions: the start (a hole there
   gets the scheme allowlist) and everything after the first literal character.
   The allowlist checks the scheme of ONE VALUE, so text after that value could
   still extend it into a scheme:

     href="${s}://${rest}"   s = "javascript", rest = "\nalert(1)//"

   rendered `javascript://%0Aalert%281%29%2F%2F` -- `javascript` has no colon,
   so it passed as a relative reference, and the template's own `:` then made
   it the scheme. These tests render templates with SEVERAL holes, because the
   defect only exists in the composition. *)

(* Render a template given as alternating literals and hole values,
   [lit0; v0; lit1; v1; ...; litN]. Error is the compile-time rejection. *)
let render_parts parts =
  let tbl = Lazy.force table in
  let acc = Buffer.create 64 in
  let rec go ctx = function
    | [] -> Ok (Buffer.contents acc)
    | lit :: rest ->
      (match A.consume_literal tbl ctx lit with
       | Error (m, _) -> Error m
       | Ok o ->
         Buffer.add_string acc o.A.emit;
         (match rest with
          | [] -> Ok (Buffer.contents acc)
          | v :: rest' ->
            (match A.consume_interp tbl o.A.ctx with
             | Error d -> Error d
             | Ok (esc, subst, ctx') ->
               Buffer.add_string acc subst;
               Buffer.add_string acc (E.apply esc v);
               go ctx' rest')))
  in
  go C.initial parts

(* The escapers a template's holes get, given its literal chunks (one hole
   between each consecutive pair). Fails the test on any rejection or on a bad
   terminal state. *)
let escapers_of what lits =
  let tbl = Lazy.force table in
  let rec go ctx acc = function
    | [] -> List.rev acc
    | lit :: rest ->
      (match A.consume_literal tbl ctx lit with
       | Error (m, _) -> Alcotest.failf "%s: literal %S rejected: %s" what lit m
       | Ok o ->
         (match rest with
          | [] ->
            if not (A.is_valid_terminal o.A.ctx) then
              Alcotest.failf "%s: ends in a bad state (%s)" what
                (C.describe o.A.ctx);
            List.rev acc
          | _ ->
            (match A.consume_interp tbl o.A.ctx with
             | Error d -> Alcotest.failf "%s: hole rejected: %s" what d
             | Ok (e, _, c') -> go c' (e :: acc) rest)))
  in
  go C.initial [] lits

(* What a browser takes as the scheme of the first quoted (or unquoted) `href`
   value in [rendered]: decode the character references the HTML parser
   decodes, strip leading C0/space and delete tab/CR/LF (the URL parser does
   both), then read scheme characters up to a `:`. None for a relative
   reference. *)
let effective_scheme rendered =
  let value =
    match String.index_opt rendered '=' with
    | None -> rendered
    | Some i ->
      let n = String.length rendered in
      if i + 1 < n && rendered.[i + 1] = '"' then
        (match String.index_from_opt rendered (i + 2) '"' with
         | Some j -> String.sub rendered (i + 2) (j - i - 2)
         | None -> String.sub rendered (i + 2) (n - i - 2))
      else
        (match String.index_from_opt rendered (i + 1) '>' with
         | Some j -> String.sub rendered (i + 1) (j - i - 1)
         | None -> String.sub rendered (i + 1) (n - i - 1))
  in
  let n = String.length value in
  let b = Buffer.create n in
  let rec dec i =
    if i >= n then ()
    else if value.[i] <> '&' then (Buffer.add_char b value.[i]; dec (i + 1))
    else
      let decoded =
        match String.index_from_opt value i ';' with
        | Some j when j - i <= 10 ->
          let ent = String.sub value (i + 1) (j - i - 1) in
          let ch =
            match ent with
            | "colon" -> Some ':' | "Tab" -> Some '\t' | "NewLine" -> Some '\n'
            | "amp" -> Some '&' | "quot" -> Some '"' | "lt" -> Some '<'
            | "gt" -> Some '>'
            | _ when String.length ent > 1 && ent.[0] = '#' ->
              (try
                 let num = String.sub ent 1 (String.length ent - 1) in
                 let code =
                   if num.[0] = 'x' || num.[0] = 'X' then
                     int_of_string
                       ("0x" ^ String.sub num 1 (String.length num - 1))
                   else int_of_string num in
                 if code < 128 then Some (Char.chr code) else None
               with _ -> None)
            | _ -> None
          in
          Option.map (fun c -> (c, j + 1)) ch
        | _ -> None
      in
      match decoded with
      | Some (c, next) -> Buffer.add_char b c; dec next
      | None -> Buffer.add_char b '&'; dec (i + 1)
  in
  dec 0;
  let v = Buffer.contents b in
  let k = ref 0 in
  while !k < String.length v && Char.code v.[!k] <= 0x20 do incr k done;
  let v = String.sub v !k (String.length v - !k) in
  let v =
    String.to_seq v
    |> Seq.filter (fun c -> c <> '\t' && c <> '\n' && c <> '\r')
    |> String.of_seq in
  let rec scan i =
    if i >= String.length v then None
    else match v.[i] with
      | ':' ->
        if i = 0 then None else Some (String.lowercase_ascii (String.sub v 0 i))
      | 'a'..'z' | 'A'..'Z' | '0'..'9' | '+' | '-' | '.' -> scan (i + 1)
      | _ -> None
  in
  scan 0

let dangerous_scheme = function
  | Some ("javascript" | "vbscript" | "data") -> true
  | _ -> false

(* The exploit shapes, as [lit; value; lit; ...]. Each compiled before the
   scheme tracking and rendered a `javascript:` URL with the values shown. *)
let url_scheme_exploits =
  [ "scheme hole then literal colon",
    [ "<a href=\""; "javascript"; "://"; "\nalert(1)//"; "\">x</a>" ];
    "hole spells the scheme head",
    [ "<a href=\""; "java"; "script:alert(1)\">x</a>" ];
    "literal head, hole spells the tail",
    [ "<a href=\"java"; "script"; ":alert(1)\">x</a>" ];
    "unquoted value",
    [ "<a href="; "javascript"; ":alert(1)>x</a>" ];
    "unquoted literal head",
    [ "<a href=java"; "script"; ":alert(1)>x</a>" ];
    "tab between hole and colon",
    [ "<a href=\""; "javascript"; "\t:alert(1)\">x</a>" ];
    "numeric reference for the colon",
    [ "<a href=\""; "javascript"; "&#58;alert(1)\">x</a>" ];
    "hex reference for the colon",
    [ "<a href=\""; "javascript"; "&#x3a;alert(1)\">x</a>" ];
    "named reference for the colon",
    [ "<a href=\""; "javascript"; "&colon;alert(1)\">x</a>" ];
    "reference after literal text in the scheme",
    [ "<a href=\"java"; "scr"; "ipt&#58;alert(1)\">x</a>" ];
    "&Tab; between hole and colon",
    [ "<a href=\""; "javascript"; "&Tab;:alert(1)\">x</a>" ];
    "reference in the literal head",
    [ "<a href=\"java&#115;"; "cript"; ":alert(1)\">x</a>" ];
    "unquoted reference in the literal head",
    [ "<a href=&#106;ava"; "script"; ":alert(1)>x</a>" ];
    "two holes then colon",
    [ "<a href=\""; "java"; ""; "script"; ":alert(1)\">x</a>" ];
    "src is a URL attribute too",
    [ "<iframe src=\""; "javascript"; ":alert(1)\"></iframe>" ] ]

(* Every shape above must be REJECTED at compile time. If one is accepted, the
   failure names the scheme it rendered. *)
let test_url_scheme_exploits_do_not_compile () =
  List.iter
    (fun (what, parts) ->
       match render_parts parts with
       | Error _ -> ()
       | Ok out ->
         Alcotest.failf "%s: compiled and rendered %s (scheme %s)" what out
           (match effective_scheme out with Some s -> s | None -> "none"))
    url_scheme_exploits

(* The tracking must not cost legitimate templates anything: each of these
   compiles, and every hole gets the escaper it got before (whole-URL at the
   very start or right after another start hole, component after any
   literal). The one deliberate change is "leading space then hole": the URL
   parser strips that space, so the hole is the start of the URL and now gets
   the scheme allowlist (it used to get the component escaper). *)
let test_url_templates_keep_their_escapers () =
  (* [p] is the path escaper: the component escaper plus a dot-segment
     refusal. It replaced [c] at every path/authority position on 2026-10-11;
     query and fragment holes keep [c]. *)
  let w = C.EscUrlWhole and c = C.EscUrlComponent and p = C.EscUrlPath in
  let case what lits want =
    Alcotest.(check (list escaper)) what want (escapers_of what lits) in
  case "whole URL" [ "<a href=\""; "\">x</a>" ] [ w ];
  case "query component" [ "<a href=\"/search?q="; "\">x</a>" ] [ c ];
  case "literal scheme" [ "<a href=\"https://x.example/"; "\">x</a>" ] [ p ];
  case "mailto" [ "<a href=\"mailto:"; "\">x</a>" ] [ p ];
  case "relative page name" [ "<a href=\"page"; ".html\">x</a>" ] [ p ];
  case "literal scheme-shaped head" [ "<a href=\"java"; "\">x</a>" ] [ p ];
  case "base then path" [ "<a href=\""; "/"; "\">x</a>" ] [ w; p ];
  case "base then query" [ "<a href=\""; "?page="; "\">x</a>" ] [ w; c ];
  case "two adjacent holes" [ "<a href=\""; ""; "\">x</a>" ] [ w; w ];
  case "hole, letters, hole" [ "<a href=\""; "x"; "\">x</a>" ] [ w; p ];
  case "base then ampersand query" [ "<a href=\""; "&page=2\">x</a>" ] [ w ];
  case "fragment after a hole" [ "<a href=\""; "#top\">x</a>" ] [ w ];
  case "leading space then hole" [ "<a href=\" "; "\">x</a>" ] [ w ];
  case "unquoted whole URL" [ "<a href="; ">x</a>" ] [ w ];
  case "unquoted relative path" [ "<a href=/p/"; ">x</a>" ] [ p ];
  case "single-quoted whole URL" [ "<a href='"; "'>x</a>" ] [ w ];
  case "colon after a settled path" [ "<a href=\""; "/a:b\">x</a>" ] [ w ];
  case "port after a literal host" [ "<a href=\"http://h:"; "/\">x</a>" ] [ p ]

(* ── URL path / query / fragment ────────────────────────────────────────
   After the scheme settles, every hole is a percent-encoded component, so it
   cannot write a delimiter. What that did not stop, until 2026-10-11, is a
   value of nothing but dots: in a path it fills a segment and becomes a DOT
   SEGMENT. `href="/users/${id}/edit"` with id = `..` rendered
   `/users/../edit`, which a browser resolves to `/edit`. *)

let test_url_positions_split_path_query_fragment () =
  let c = C.EscUrlComponent and p = C.EscUrlPath and w = C.EscUrlWhole in
  let case what lits want =
    Alcotest.(check (list escaper)) what want (escapers_of what lits) in
  case "path segment" [ "<a href=\"/users/"; "/edit\">x</a>" ] [ p ];
  case "path, then query" [ "<a href=\"/u/"; "?tab="; "\">x</a>" ] [ p; c ];
  case "query, then fragment" [ "<a href=\"/s?q="; "#"; "\">x</a>" ] [ c; c ];
  case "path, then fragment" [ "<a href=\"/doc/"; "#"; "\">x</a>" ] [ p; c ];
  case "question mark inside a query is data"
    [ "<a href=\"/s?a=1?b="; "\">x</a>" ] [ c ];
  case "bare query" [ "<a href=\"?page="; "\">x</a>" ] [ c ];
  case "bare fragment" [ "<a href=\"#"; "\">x</a>" ] [ c ];
  case "whole URL then query" [ "<a href=\""; "?page="; "\">x</a>" ] [ w; c ];
  case "unquoted query" [ "<a href=?q="; ">x</a>" ] [ c ];
  case "authority is a path-class position"
    [ "<a href=\"https://"; "/x\">x</a>" ] [ p ];
  (* An entity spelling of `?` leaves the walk in the path: the over-strict
     direction, since only the path escaper refuses anything. *)
  case "entity question mark stays in the path"
    [ "<a href=\"/s&#63;q="; "\">x</a>" ] [ p ]
  ;
  (* ... and the `#` of a numeric reference does not start a fragment. (A
     hole RIGHT after the reference is rejected since 2026-10-11 -- see the
     escape-completion exploits -- so a literal byte separates them.) *)
  case "numeric reference is not a fragment"
    [ "<a href=\"/a/&#46;-"; "/b\">x</a>" ] [ p ]

(* The path of the first URL attribute value in [rendered], as the browser
   resolves it: entity-decode `&amp;` and decimal references, cut the query and fragment, read `\`
   as `/` (special schemes do), drop an authority, then remove dot segments --
   including their percent-encoded spellings, which the URL parser honours. *)
let resolved_path_segments rendered =
  let value =
    match String.index_opt rendered '=' with
    | None -> rendered
    | Some i ->
      let n = String.length rendered in
      let quoted = i + 1 < n && rendered.[i + 1] = '"' in
      let start = if quoted then i + 2 else i + 1 in
      let stop =
        match String.index_from_opt rendered start (if quoted then '"' else '>')
        with Some j -> j | None -> n in
      String.sub rendered start (stop - start)
  in
  let value =
    let b = Buffer.create (String.length value) in
    let n = String.length value in
    let rec go i =
      if i >= n then ()
      else if i + 5 <= n && String.sub value i 5 = "&amp;" then
        (Buffer.add_char b '&'; go (i + 5))
      else if i + 2 < n && value.[i] = '&' && value.[i + 1] = '#'
              && Option.is_some (String.index_from_opt value i ';') then begin
        let j = String.index_from value i ';' in
        match int_of_string_opt (String.sub value (i + 2) (j - i - 2)) with
        | Some code when code < 128 ->
          Buffer.add_char b (Char.chr code); go (j + 1)
        | _ -> Buffer.add_char b '&'; go (i + 1)
      end
      else (Buffer.add_char b (if value.[i] = '\\' then '/' else value.[i]);
            go (i + 1)) in
    go 0; Buffer.contents b in
  let cut c v = match String.index_opt v c with
    | Some i -> String.sub v 0 i | None -> v in
  let v = cut '#' (cut '?' value) in
  let v =
    match String.index_opt v ':' with
    | Some i when i > 0 && not (String.contains (String.sub v 0 i) '/') ->
      String.sub v (i + 1) (String.length v - i - 1)
    | _ -> v in
  let v =
    if String.length v >= 2 && String.sub v 0 2 = "//" then
      (match String.index_from_opt v 2 '/' with
       | Some j -> String.sub v j (String.length v - j)
       | None -> "/")
    else v in
  let is_dot s = String.lowercase_ascii s = "." || String.lowercase_ascii s = "%2e" in
  let is_dotdot s =
    match String.lowercase_ascii s with
    | ".." | ".%2e" | "%2e." | "%2e%2e" -> true
    | _ -> false in
  let segs = match String.split_on_char '/' v with "" :: r -> r | r -> r in
  List.fold_left
    (fun acc seg ->
       if is_dot seg then acc
       else if is_dotdot seg then (match acc with [] -> [] | _ :: t -> t)
       else seg :: acc)
    [] segs
  |> List.rev

let rec is_prefix pre l =
  match pre, l with
  | [], _ -> true
  | x :: pre', y :: l' -> x = y && is_prefix pre' l'
  | _ -> false

(* Every path hole, with every dot-ish payload: the resolved path keeps the
   template's literal prefix. Before the path escaper, the first shape
   rendered `/users/../edit` and resolved to `/edit`. *)
let test_url_path_holes_cannot_traverse () =
  let payloads =
    [ ".."; "."; "..."; "%2e%2e"; ".%2e"; "%2E%2E"; "../admin"; "..\\admin";
      "..%2fadmin"; ".. "; "..;"; "x"; "" ] in
  let shapes =
    [ "users",  [ "<a href=\"/users/"; "/edit\">x</a>" ];
      "static", [ "<img src=\"/static/"; "\">" ];
      "a",      [ "<a href=\"/a/."; "/b\">x</a>" ];
      "a",      [ "<a href=\"/a/"; "."; "/b\">x</a>" ];
      "files",  [ "<a href=\"https://h.example/files/"; "\">x</a>" ];
      "users",  [ "<a href=/users/"; "/edit>x</a>" ];
      "u",      [ "<a href=\"/u/"; "/"; "\">x</a>" ];
      "api",    [ "<form action=\"/api/"; "/save\"></form>" ];
      "img",    [ "<a href=\""; "/img/"; "\">x</a>" ];
      (* A COMPLETE escape for a dot right before the hole. (`&#46;` here
         used to be a shape too; a hole right after a reference is now a
         compile error, see the escape-completion exploits.) *)
      "a",      [ "<a href=\"/a/%2e"; "/b\">x</a>" ];
      "a",      [ "<a href=\"/a/%2E"; "/b\">x</a>" ] ] in
  List.iter
    (fun (prefix, shape) ->
       List.iter
         (fun p1 ->
            List.iter
              (fun p2 ->
                 let parts =
                   match shape with
                   | [ a; b ] -> [ a; p1; b ]
                   | [ a; b; c ] -> [ a; p1; b; p2; c ]
                   | s -> s in
                 (* The whole-URL hole is the author's to choose; only the
                    path holes after it are under test. *)
                 let parts =
                   match parts with
                   | [ a; _; b; v; c ] when a = "<a href=\"" ->
                     [ a; "/base"; b; v; c ]
                   | ps -> ps in
                 match render_parts parts with
                 | Error e -> Alcotest.failf "legitimate shape rejected: %s" e
                 | Ok out ->
                   let segs = resolved_path_segments out in
                   let want =
                     if List.hd parts = "<a href=\"" then [ "base"; prefix ]
                     else [ prefix ] in
                   if not (is_prefix want segs) then
                     Alcotest.failf "%S resolves to /%s, outside /%s/" out
                       (String.concat "/" segs) (String.concat "/" want))
              payloads)
         payloads)
    shapes

(* The refusal is confined to the path: a query or fragment value of `..` is
   data and must come out unchanged, and a path value with anything besides
   dots is untouched. *)
let test_url_query_and_fragment_keep_dots () =
  let check what parts want =
    match render_parts parts with
    | Error e -> Alcotest.failf "%s: rejected: %s" what e
    | Ok out -> Alcotest.(check string) what want out in
  check "query value of dots"
    [ "<a href=\"/s?q="; ".."; "\">x</a>" ] "<a href=\"/s?q=..\">x</a>";
  check "fragment of dots"
    [ "<a href=\"/doc#"; ".."; "\">x</a>" ] "<a href=\"/doc#..\">x</a>";
  check "version in a path"
    [ "<a href=\"/pkg/"; "0.2.3"; "/\">x</a>" ] "<a href=\"/pkg/0.2.3/\">x</a>";
  check "dot segment in a path"
    [ "<a href=\"/users/"; ".."; "/edit\">x</a>" ]
    "<a href=\"/users/zSoyz/edit\">x</a>"

(* Every allowed URL shape, with every scheme payload in every hole: nothing
   renders a dangerous scheme. The escaper-choice test above says what is
   chosen; this says what comes out. *)
let test_url_corpus_renders_no_dangerous_scheme () =
  let payloads =
    [ "javascript"; "javascript:alert(1)"; "JaVaScRiPt:alert(1)";
      "java\tscript:alert(1)"; " javascript:alert(1)"; "\001javascript:x";
      "java"; "script"; ":alert(1)"; "script:alert(1)"; "&#58;";
      "data:text/html,x"; "vbscript:x"; "javascript&#58;x"; "" ] in
  let shapes =
    [ [ "<a href=\""; "\">x</a>" ];
      [ "<a href=\""; ""; "\">x</a>" ];
      [ "<a href=\""; "x"; "\">x</a>" ];
      [ "<a href=\""; "/"; "\">x</a>" ];
      [ "<a href=\"java"; "\">x</a>" ];
      [ "<a href=\"java"; ""; "\">x</a>" ];
      [ "<a href="; ">x</a>" ];
      [ "<a href=\" "; "\">x</a>" ];
      [ "<a href=\""; "&page=2\">x</a>" ] ] in
  List.iter
    (fun shape ->
       List.iter
         (fun p1 ->
            List.iter
              (fun p2 ->
                 let parts =
                   match shape with
                   | [ a; b ] -> [ a; p1; b ]
                   | [ a; b; c ] -> [ a; p1; b; p2; c ]
                   | s -> s in
                 match render_parts parts with
                 | Error e -> Alcotest.failf "legitimate shape rejected: %s" e
                 | Ok out ->
                   if dangerous_scheme (effective_scheme out) then
                     Alcotest.failf "rendered a dangerous scheme: %S" out)
              payloads)
         payloads)
    shapes

(* The pre-fix rendering, asserted exactly, so the regression direction is
   visible: the scheme-hole template is now a compile error carrying a reason
   that names the colon. *)
let test_scheme_colon_rejection_names_the_colon () =
  match render_parts [ "<a href=\""; "javascript"; "://"; "x"; "\">x</a>" ] with
  | Ok out -> Alcotest.failf "compiled: %s" out
  | Error m ->
    let contains s sub =
      let n = String.length s and k = String.length sub in
      let rec go i = i + k <= n && (String.sub s i k = sub || go (i + 1)) in
      go 0 in
    Alcotest.(check bool) "message names the scheme" true (contains m "scheme")

(* ── A hole that finishes an escape sequence (2026-10-11) ───────────────
   The URL path escaper refuses a value of nothing but dots and
   percent-encodes everything else. Neither helps when the TEMPLATE has
   already written the start of an escape and the hole only has to finish it:
   `href="/users/.%${x}/edit"` with x = `2e` rendered `/users/.%2e/edit`,
   which the URL parser reads as `/users/../edit` and resolves to `/edit`. The
   same holds for `&#37;` / `&percnt;` (which decode to the `%`), and for a
   numeric character reference the hole can complete (`&#${x}` with x = `46`
   is a dot, with x = `58` a colon). Each shape below compiled on the base and
   rendered the traversal or scheme shown on failure. *)
let url_escape_completion_exploits =
  [ "percent before a path hole",
    [ "<a href=\"/users/.%"; "2e"; "/edit\">x</a>" ];
    "percent and one hex digit before a path hole",
    [ "<a href=\"/users/.%2"; "e"; "/edit\">x</a>" ];
    "&#37; before a path hole",
    [ "<a href=\"/users/.&#37;"; "2e"; "/edit\">x</a>" ];
    "&#x25; before a path hole",
    [ "<a href=\"/users/.&#x25;"; "2e"; "/edit\">x</a>" ];
    "&#37 without its semicolon",
    [ "<a href=\"/users/.&#37"; "2e"; "/edit\">x</a>" ];
    "&percnt; before a path hole",
    [ "<a href=\"/users/.&percnt;"; "2e"; "/edit\">x</a>" ];
    "percent then a hex digit as a reference",
    [ "<a href=\"/users/.%&#50;"; "e"; "/edit\">x</a>" ];
    "hole finishes a numeric reference to a dot",
    [ "<a href=\"/users/.&#"; "46"; "/edit\">x</a>" ];
    "unquoted percent before a path hole",
    [ "<a href=/users/.%"; "2e"; "/edit>x</a>" ];
    "percent before a hole, after a literal host",
    [ "<a href=\"https://h.example/a/.%"; "2e"; "/b\">x</a>" ];
    "percent after a whole-URL hole",
    [ "<a href=\""; "/base/."; "%"; "2e"; "/x\">x</a>" ];
    "percent while the scheme is still open",
    [ "<a href=\".%"; "2e"; "/x\">x</a>" ];
    "&#37; while the scheme is still open",
    [ "<a href=\".&#37;"; "2e"; "/x\">x</a>" ];
    "&percnt; after a whole-URL hole",
    [ "<a href=\""; "."; "&percnt;"; "2e"; "/x\">x</a>" ];
    (* The scheme twin, found while closing the above: the hole finishes a
       numeric reference to `:`. *)
    "hole finishes a numeric reference to a colon",
    [ "<a href=\"javascript&#"; "58"; "alert(1)\">x</a>" ];
    "hole finishes a hex reference to a colon",
    [ "<a href=\"javascript&#x"; "3a"; "alert(1)\">x</a>" ] ]

(* Every shape is tried before failing, so a regression report lists all of
   them rather than the first. *)
let fail_if_any_compiled describe exploits =
  let compiled =
    List.filter_map
      (fun (what, parts) ->
         match render_parts parts with
         | Error _ -> None
         | Ok out -> Some (what ^ ": compiled and rendered " ^ describe out))
      exploits in
  if compiled <> [] then
    Alcotest.failf "%d of %d compiled:\n%s" (List.length compiled)
      (List.length exploits) (String.concat "\n" compiled)

let test_url_escape_completion_exploits_do_not_compile () =
  fail_if_any_compiled
    (fun out ->
       Printf.sprintf "%s (path /%s, scheme %s)" out
         (String.concat "/" (resolved_path_segments out))
         (match effective_scheme out with Some s -> s | None -> "none"))
    url_escape_completion_exploits

(* What must keep compiling: a COMPLETE percent-escape or reference before a
   hole, and a `%` in a query or fragment (a dot segment means nothing there). *)
let test_url_complete_escapes_keep_compiling () =
  let c = C.EscUrlComponent and p = C.EscUrlPath and w = C.EscUrlWhole in
  let case what lits want =
    Alcotest.(check (list escaper)) what want (escapers_of what lits) in
  case "complete percent-escape" [ "<a href=\"/a/%20"; "\">x</a>" ] [ p ];
  case "percent-escape, then a segment" [ "<a href=\"/a%2Fb/"; "\">x</a>" ] [ p ];
  case "percent in a query" [ "<a href=\"/s?q=%"; "\">x</a>" ] [ c ];
  case "percent in a fragment" [ "<a href=\"/d#%"; "\">x</a>" ] [ c ];
  case "reference then a separator" [ "<a href=\"/a/&#46;b/"; "\">x</a>" ] [ p ];
  case "ampersand in a path" [ "<a href=\"/a&amp;b/"; "\">x</a>" ] [ p ];
  case "base then ampersand query" [ "<a href=\""; "&page=2\">x</a>" ] [ w ];
  case "base then percent-escape" [ "<a href=\""; "%20"; "\">x</a>" ] [ w; p ]

(* ── CSS url(): a hole must not choose the scheme (2026-10-11) ─────────
   The same composition shape the href scheme fix closed: `url(${s}:x)`
   checked `s` alone, which has no colon and so passed as a relative
   reference, and the template's own `:` then made it the scheme. No current
   browser runs `javascript:` from CSS, so this was not executable; the owner
   decided on 2026-10-11 that it follows the same rule as `href` anyway. *)

(* The scheme a browser would read from the first url(...) in [rendered]:
   decode character references (as an attribute would) AND CSS escapes (as
   the CSS tokenizer would) -- doing both regardless of context only makes
   the check stricter -- strip quotes and whitespace, then read a scheme. *)
let css_url_scheme rendered =
  let lower = String.lowercase_ascii rendered in
  let find sub =
    let n = String.length lower and k = String.length sub in
    let rec go i = if i + k > n then None
      else if String.sub lower i k = sub then Some i else go (i + 1) in
    go 0 in
  match find "url(" with
  | None -> None
  | Some i ->
    let start = i + 4 in
    let stop =
      match String.index_from_opt rendered start ')' with
      | Some j -> j | None -> String.length rendered in
    let v = String.sub rendered start (stop - start) in
    let ent v =
      let n = String.length v in
      let b = Buffer.create n in
      let rec go i =
        if i >= n then ()
        else if v.[i] = '&' then begin
          let j = ref (i + 1) in
          while !j < n && (match v.[!j] with
              | 'a'..'z' | 'A'..'Z' | '0'..'9' | '#' -> true | _ -> false)
          do incr j done;
          let body = String.sub v (i + 1) (!j - i - 1) in
          let next = if !j < n && v.[!j] = ';' then !j + 1 else !j in
          let ch =
            match String.lowercase_ascii body with
            | "colon" -> Some ':' | "quot" -> Some '"' | "apos" -> Some '\''
            | "amp" -> Some '&' | "tab" -> Some '\t' | "newline" -> Some '\n'
            | b when String.length b > 1 && b.[0] = '#' ->
              (try
                 let num = String.sub b 1 (String.length b - 1) in
                 let code =
                   if num.[0] = 'x' then
                     int_of_string
                       ("0x" ^ String.sub num 1 (String.length num - 1))
                   else int_of_string num in
                 if code < 128 then Some (Char.chr code) else None
               with _ -> None)
            | _ -> None in
          match ch with
          | Some c -> Buffer.add_char b c; go next
          | None -> Buffer.add_char b '&'; go (i + 1)
        end
        else (Buffer.add_char b v.[i]; go (i + 1)) in
      go 0; Buffer.contents b in
    let css v =
      let n = String.length v in
      let b = Buffer.create n in
      let is_hex c = match c with
        | '0'..'9' | 'a'..'f' | 'A'..'F' -> true | _ -> false in
      let rec go i =
        if i >= n then ()
        else if v.[i] = '\\' && i + 1 < n then begin
          if is_hex v.[i + 1] then begin
            let j = ref (i + 1) in
            while !j < n && !j < i + 7 && is_hex v.[!j] do incr j done;
            let code =
              int_of_string ("0x" ^ String.sub v (i + 1) (!j - i - 1)) in
            Buffer.add_char b (if code < 128 then Char.chr code else '?');
            go (if !j < n && (v.[!j] = ' ' || v.[!j] = '\t' || v.[!j] = '\n')
                then !j + 1 else !j)
          end
          else (Buffer.add_char b v.[i + 1]; go (i + 2))
        end
        else (Buffer.add_char b v.[i]; go (i + 1)) in
      go 0; Buffer.contents b in
    let v = css (ent v) in
    let v =
      String.to_seq v
      |> Seq.filter (fun c -> c <> '\t' && c <> '\n' && c <> '\r')
      |> String.of_seq in
    let k = ref 0 in
    while !k < String.length v
          && (Char.code v.[!k] <= 0x20 || v.[!k] = '"' || v.[!k] = '\'')
    do incr k done;
    let v = String.sub v !k (String.length v - !k) in
    let rec scan i =
      if i >= String.length v then None
      else match v.[i] with
        | ':' -> if i = 0 then None
          else Some (String.lowercase_ascii (String.sub v 0 i))
        | 'a'..'z' | 'A'..'Z' | '0'..'9' | '+' | '-' | '.' -> scan (i + 1)
        | _ -> None in
    scan 0

let css_url_scheme_exploits =
  [ "style attr: hole then literal colon",
    [ "<div style=\"background:url("; "javascript"; ":alert(1))\">x</div>" ];
    "style attr: quoted url",
    [ "<div style=\"background:url('"; "javascript"; ":alert(1)')\">x</div>" ];
    "style attr: literal head, hole spells the tail",
    [ "<div style=\"background:url(java"; "script"; ":alert(1))\">x</div>" ];
    "style attr: hole, letters, hole, colon",
    [ "<div style=\"background:url("; "java"; "s"; "cript"; ":x)\">x</div>" ];
    "style attr: two adjacent holes then colon",
    [ "<div style=\"background:url("; "java"; ""; "script"; ":x)\">x</div>" ];
    "style attr: tab between hole and colon",
    [ "<div style=\"background:url('"; "javascript"; "\t:x')\">x</div>" ];
    "style attr: numeric reference for the colon",
    [ "<div style=\"background:url("; "javascript"; "&#58;x)\">x</div>" ];
    "style attr: named reference for the colon",
    [ "<div style=\"background:url("; "javascript"; "&colon;x)\">x</div>" ];
    "style attr: CSS escape for the colon",
    [ "<div style=\"background:url("; "javascript"; "\\3a x)\">x</div>" ];
    "style attr: hole finishes a numeric reference",
    [ "<div style=\"background:url(javascript&#"; "58"; "x)\">x</div>" ];
    "style attr: hole finishes a CSS escape",
    [ "<div style=\"background:url(javascript\\"; "00003a"; "x)\">x</div>" ];
    "style attr: url after a declaration",
    [ "<div style=\"color:red;background:url("; "javascript"; ":x)\">x</div>" ];
    "style body: hole then literal colon",
    [ "<style>a{background:url("; "javascript"; ":x)}</style>" ];
    "style body: quoted, hole finishes a CSS escape",
    [ "<style>a{background:url(\"javascript\\"; "00003a"; "x\")}</style>" ];
    "style body: literal head, hole spells the tail",
    [ "<style>a{background:url(java"; "script"; ":x)}</style>" ] ]

let test_css_url_scheme_exploits_do_not_compile () =
  fail_if_any_compiled
    (fun out ->
       Printf.sprintf "%s (scheme %s)" out
         (match css_url_scheme out with Some s -> s | None -> "none"))
    css_url_scheme_exploits

(* Every honest CSS url() shape still compiles and every hole still gets the
   CSS url escaper. *)
(* A `url(...)` hole in a `style` attribute: the browser decodes the
   attribute's character references, then parses the CSS.  The value must not
   be able to write a byte through a reference.  Until 2027-01-01 the escaper
   kept `&`, so `x&#41;;position:fixed` closed the `url(`. *)
let html_decode (s : string) : string =
  (* What an attribute value decodes to, for the references a value can spell:
     `&amp;`, and decimal and hex numeric ones. *)
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i >= n then ()
    else if s.[i] <> '&' then (Buffer.add_char b s.[i]; go (i + 1))
    else
      match String.index_from_opt s i ';' with
      | Some j when j - i <= 10 ->
        let body = String.sub s (i + 1) (j - i - 1) in
        let code =
          if body = "amp" then Some 38
          else if String.length body > 1 && body.[0] = '#' then
            (let d = String.sub body 1 (String.length body - 1) in
             int_of_string_opt (if d.[0] = 'x' || d.[0] = 'X' then "0" ^ d else d))
          else None
        in
        (match code with
         | Some c when c < 256 -> Buffer.add_char b (Char.chr c); go (j + 1)
         | _ -> Buffer.add_char b '&'; go (i + 1))
      | _ -> Buffer.add_char b '&'; go (i + 1)
  in
  go 0;
  Buffer.contents b

let test_css_url_attr_value_cannot_decode_out () =
  let values =
    [ "x&#41;;position:fixed;top:0"; "x&#x29;;position:fixed"; "x&#39;&#41;;top:0;x:url(&#39;";
      "x&#34;&#41;;top:0"; "javascript&#58;alert(1)"; "java&#9;script:alert(1)"; "a&amp;#41;b";
      "x&#92;29 ;top:0"; "x&#32;y"; "&#41;"; "&"; "a&b"; "/img/a.png?v=2&x=1" ]
  in
  List.iter
    (fun v ->
      let out = E.apply C.EscCssUrlAttr v in
      let seen = html_decode out in
      (* What the CSS parser receives is what the body form writes: no byte
         that ends a url-token or a CSS string. *)
      Alcotest.(check string) (Printf.sprintf "decoded attribute for %S" v) (E.apply C.EscCssUrl v) seen;
      String.iter
        (fun c ->
          if List.mem c [ '('; ')'; '"'; '\''; '\\'; ' '; '<'; '>' ] || Char.code c < 32 then
            Alcotest.failf "%S reaches the CSS parser as %S, which holds %C" v seen c)
        seen)
    values;
  (* The control: the body form in an attribute is the bug. *)
  Alcotest.(check bool) "the body escaper would let `)` through a reference" true
    (String.contains (html_decode (E.apply C.EscCssUrl "x&#41;;position:fixed")) ')');
  (* And the attribute is where the template puts the attribute form. *)
  Alcotest.(check (list escaper)) "style attribute" [ C.EscCssUrlAttr ]
    (escapers_of "attr" [ "<div style=\"background:url("; ")\">x</div>" ]);
  Alcotest.(check (list escaper)) "style body" [ C.EscCssUrl ]
    (escapers_of "body" [ "<style>a{background:url("; ")}</style>" ])

(* Every honest CSS url() shape still compiles, and every hole gets the CSS
   url escaper of its position. *)
let test_css_url_templates_keep_compiling () =
  (* [a]: in a `style` attribute, where `&` must be a reference; [u]: in a
     `<style>` body, where nothing is decoded. *)
  let u = C.EscCssUrl and a = C.EscCssUrlAttr and v = C.EscCssValue in
  let case what lits want =
    Alcotest.(check (list escaper)) what want (escapers_of what lits) in
  case "whole url" [ "<div style=\"background:url("; ")\">x</div>" ] [ a ];
  case "quoted whole url"
    [ "<div style=\"background:url('"; "')\">x</div>" ] [ a ];
  case "entity-quoted whole url"
    [ "<div style=\"background:url(&quot;"; "&quot;)\">x</div>" ] [ a ];
  case "path then hole"
    [ "<div style=\"background:url(/img/"; ".png)\">x</div>" ] [ a ];
  case "literal scheme then hole"
    [ "<div style=\"background:url(https://cdn.example/"; ")\">x</div>" ] [ a ];
  case "base then path"
    [ "<div style=\"background:url("; "/"; ")\">x</div>" ] [ a; a ];
  case "adjacent holes"
    [ "<div style=\"background:url("; ""; ")\">x</div>" ] [ a; a ];
  case "base then query"
    [ "<div style=\"background:url("; "?v="; ")\">x</div>" ] [ a; a ];
  case "value after the url"
    [ "<div style=\"background:url("; ") no-repeat;color:"; "\">x</div>" ]
    [ a; v ];
  case "colon after a settled path"
    [ "<div style=\"background:url("; "/a:b)\">x</div>" ] [ a ];
  case "style body" [ "<style>a{background:url("; ")}</style>" ] [ u ];
  case "style body, two urls"
    [ "<style>a{background:url("; ")} b{background:url(/x/"; ")}</style>" ]
    [ u; u ];
  case "style body, literal scheme"
    [ "<style>@import url(https://fonts.example/css?family="; ");</style>" ]
    [ u ]

(* Every honest shape, with every scheme payload in every hole: nothing
   renders a dangerous scheme. *)
let test_css_url_corpus_renders_no_dangerous_scheme () =
  let payloads =
    [ "javascript"; "javascript:alert(1)"; "JaVaScRiPt:x"; "java\tscript:x";
      " javascript:x"; "java"; "script"; ":alert(1)"; "script:x";
      "\\3a"; "3a"; "00003a"; "58"; "data:text/html,x"; "vbscript:x"; "" ] in
  let shapes =
    [ [ "<div style=\"background:url("; ")\">x</div>" ];
      [ "<div style=\"background:url("; ""; ")\">x</div>" ];
      [ "<div style=\"background:url("; "x"; ")\">x</div>" ];
      [ "<div style=\"background:url("; "/"; ")\">x</div>" ];
      [ "<div style=\"background:url('"; "')\">x</div>" ];
      [ "<div style=\"background:url(java"; ")\">x</div>" ];
      [ "<style>a{background:url("; ")}</style>" ];
      [ "<style>a{background:url(\""; "\")}</style>" ];
      [ "<style>a{background:url(java"; ""; ")}</style>" ] ] in
  List.iter
    (fun shape ->
       List.iter
         (fun p1 ->
            List.iter
              (fun p2 ->
                 let parts =
                   match shape with
                   | [ a; b ] -> [ a; p1; b ]
                   | [ a; b; c ] -> [ a; p1; b; p2; c ]
                   | s -> s in
                 match render_parts parts with
                 | Error e -> Alcotest.failf "legitimate shape rejected: %s" e
                 | Ok out ->
                   (match css_url_scheme out with
                    | Some ("javascript" | "vbscript" | "data") ->
                      Alcotest.failf "rendered a dangerous scheme: %S" out
                    | _ -> ()))
              payloads)
         payloads)
    shapes

let corpus_tests =
  [ Alcotest.test_case "no payload emits structural bytes" `Quick
      test_no_payload_emits_structural_bytes;
    Alcotest.test_case "no payload moves the parser" `Quick
      test_no_payload_moves_the_parser;
    Alcotest.test_case "rendered output stays well-formed" `Quick
      test_rendered_output_is_still_well_formed;
    Alcotest.test_case "js expression holes are inert literals" `Quick
      test_js_expression_holes_are_inert_literals;
    Alcotest.test_case "reported rows render as expected" `Quick
      test_reported_rows_render_as_expected;
    Alcotest.test_case "reported rows that must not compile" `Quick
      test_reported_rows_that_must_not_compile;
    Alcotest.test_case "url scheme exploits do not compile" `Quick
      test_url_scheme_exploits_do_not_compile;
    Alcotest.test_case "url templates keep their escapers" `Quick
      test_url_templates_keep_their_escapers;
    Alcotest.test_case "url corpus renders no dangerous scheme" `Quick
      test_url_corpus_renders_no_dangerous_scheme;
    Alcotest.test_case "url positions split path, query, fragment" `Quick
      test_url_positions_split_path_query_fragment;
    Alcotest.test_case "url path holes cannot traverse" `Quick
      test_url_path_holes_cannot_traverse;
    Alcotest.test_case "url query and fragment keep dots" `Quick
      test_url_query_and_fragment_keep_dots;
    Alcotest.test_case "scheme colon rejection names the scheme" `Quick
      test_scheme_colon_rejection_names_the_colon;
    Alcotest.test_case "url escape-completion exploits do not compile" `Quick
      test_url_escape_completion_exploits_do_not_compile;
    Alcotest.test_case "url complete escapes keep compiling" `Quick
      test_url_complete_escapes_keep_compiling;
    Alcotest.test_case "css url scheme exploits do not compile" `Quick
      test_css_url_scheme_exploits_do_not_compile;
    Alcotest.test_case "css url templates keep compiling" `Quick
      test_css_url_templates_keep_compiling;
    Alcotest.test_case "css url: a value's character reference cannot leave url( in a style attribute" `Quick
      test_css_url_attr_value_cannot_decode_out;
    Alcotest.test_case "css url corpus renders no dangerous scheme" `Quick
      test_css_url_corpus_renders_no_dangerous_scheme ]

let automaton_tests =
  [ Alcotest.test_case "pcdata" `Quick test_pcdata_stays_pcdata;
    Alcotest.test_case "enters url attr" `Quick test_enters_double_quoted_url_attr;
    Alcotest.test_case "url start vs mid" `Quick test_url_start_vs_mid;
    Alcotest.test_case "script body is js" `Quick test_script_body_is_js;
    Alcotest.test_case "stray quotes do not desync the js tracker" `Quick
      test_stray_quotes_do_not_desynchronise_the_js_tracker;
    Alcotest.test_case "style body is css" `Quick test_style_body_is_css;
    Alcotest.test_case "textarea body is html" `Quick test_textarea_body_is_html;
    Alcotest.test_case "close tag leaves raw text" `Quick test_close_tag_leaves_raw_text;
    Alcotest.test_case "close tag case-insensitive" `Quick test_close_tag_is_case_insensitive;
    Alcotest.test_case "unrelated close tag stays" `Quick test_unrelated_close_tag_stays_in_script;
    Alcotest.test_case "event handler attr is js" `Quick test_event_handler_attr_is_js;
    Alcotest.test_case "style attr is css" `Quick test_style_attr_is_css;
    Alcotest.test_case "plain attr" `Quick test_plain_attr_is_attr_escaper;
    Alcotest.test_case "unquoted attr substitution" `Quick test_unquoted_attr_gets_substituted_quote;
    Alcotest.test_case "substituted quote closed" `Quick test_substituted_quote_is_closed;
    Alcotest.test_case "rejected positions" `Quick test_rejected_positions;
    Alcotest.test_case "rejections name the construct" `Quick
      test_rejections_name_the_construct;
    Alcotest.test_case "terminal validity" `Quick test_terminal_validity;
    Alcotest.test_case "literal emitted verbatim" `Quick test_literal_is_emitted_unchanged_when_no_substitution ]

(* ── Attribute classification agrees with the shipped table ───────────────
   stdlib/html.march carries a SECOND copy of the [attrs] rules, because
   Html.tag classifies attribute names at runtime and stdlib is loaded from a
   directory (a generated _build artifact would not be on the shipped path).
   This test is what keeps the copy honest: it pins what the .tbl classifies
   these names as, so editing the table without editing html.march fails here.

   Duplication caught by a test rather than prevented by construction is a
   compromise, and it is only acceptable because Html.tag is deprecated in
   favour of ~H, which needs no runtime classification at all. *)

let test_attr_classification_matches_html_march () =
  let t =
    let candidates =
      [ "specs/security/html-contexts.tbl";
        "../../specs/security/html-contexts.tbl";
        "../../../specs/security/html-contexts.tbl" ] in
    match List.find_opt Sys.file_exists candidates with
    | None -> Alcotest.failf "shipped table not found (cwd %s)" (Sys.getcwd ())
    | Some p ->
      (match P.parse_file p with
       | Ok t -> t
       | Error e -> Alcotest.failf "shipped table failed to parse: %s" e)
  in
  let cls name = P.classify t.P.attrs name in
  let check name expected =
    Alcotest.(check (option string))
      (Printf.sprintf "attr %S classifies as %s" name expected)
      (Some expected) (cls name)
  in
  (* Every url attribute listed in Html.url_attr_names(). The second row
     arrived with the 2026-08-20 fix; each was falling through to `normal`,
     which passes `javascript:` untouched. *)
  List.iter (fun n -> check n "url")
    [ "href"; "src"; "action"; "formaction"; "poster"; "cite"; "background";
      "xlink:href"; "data"; "ping"; "manifest"; "longdesc" ];
  check "style" "style";
  (* Rejected outright -- Html.refused_attr_names(). *)
  List.iter (fun n -> check n "srcset") [ "srcset" ];
  List.iter (fun n -> check n "htmldoc") [ "srcdoc" ];
  (* Event handlers -- Html.tag refuses these outright rather than escaping. *)
  List.iter (fun n -> check n "script") [ "onerror"; "onclick"; "onload"; "on" ];
  (* Everything else falls through to normal. `data` is matched EXACTLY, so the
     whole `data-*` family must NOT be swept into the URL class with it -- a
     `data*` glob there would have changed the escaper on every data attribute
     in every template. *)
  List.iter (fun n -> check n "normal")
    [ "class"; "id"; "data-id"; "data-url"; "datalist"; "title"; "alt";
      "width" ];
  (* Case-insensitivity: HTML attribute names are, and so is the classifier. *)
  check "HREF" "url";
  check "OnClick" "script"

let tests =
  [ ("ctxesc table parser",
     [ Alcotest.test_case "minimal transition" `Quick test_parses_a_minimal_transition;
       Alcotest.test_case "tags/attrs sections" `Quick test_parses_classification_sections;
       Alcotest.test_case "pattern vocabulary" `Quick test_pattern_vocabulary;
       Alcotest.test_case "wildcard and unchanged" `Quick test_wildcard_and_unchanged_contexts;
       Alcotest.test_case "substitution + diagnostic" `Quick test_substitution_and_diagnostic_are_read;
       Alcotest.test_case "rejects unknown state" `Quick test_rejects_unknown_state;
       Alcotest.test_case "rejects unknown pattern" `Quick test_rejects_unknown_pattern;
       Alcotest.test_case "rejects unknown class" `Quick test_rejects_unknown_class_name;
       Alcotest.test_case "rejects wrong field count" `Quick test_rejects_wrong_field_count;
       Alcotest.test_case "rejects row outside section" `Quick test_rejects_row_outside_a_section;
       Alcotest.test_case "shipped table parses" `Quick test_shipped_table_parses ]);
    ("ctxesc automaton", automaton_tests);
    ("ctxesc rendered-output attack corpus", corpus_tests);
    ("ctxesc attr classification",
     [ Alcotest.test_case "html.march copy matches the shipped table" `Quick
         test_attr_classification_matches_html_march ]) ]
