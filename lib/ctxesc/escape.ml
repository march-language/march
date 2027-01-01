(** Contextual escapers, OCaml side.

    A direct mirror of [runtime/march_ctx_escape.c]. The compiled backend calls
    the C version; the interpreter calls this one. They MUST agree — an
    interpreter that escapes differently from compiled code is exactly the class
    of bug that hid the ~H ADT misread for so long (see
    [specs/progress/2026-08-05-h-sigil-adt-misread.md], where the interpreter
    was correct throughout and only compiled output was vulnerable).

    [test/test_ctxesc.ml] runs the same corpus through both via the C test
    binary's `--dump` mode, so a divergence fails the build rather than shipping.

    Read [specs/security/README.md] before changing any of these: the URL and
    CSS escapers are allowlists on purpose. *)

module C = Context

let buf_add_hex2 b c =
  let hexd = "0123456789ABCDEF" in
  Buffer.add_char b hexd.[(Char.code c lsr 4) land 0xF];
  Buffer.add_char b hexd.[Char.code c land 0xF]

let is_unreserved c =
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
  || c = '-' || c = '_' || c = '.' || c = '~'

(* The backtick is escaped in attribute values only: old IE accepted it as an
   attribute delimiter, so a value containing one could break out of a
   double-quoted attribute. Harmless in PCDATA, but kept minimal there. *)
let html_like ~attr s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
       match c with
       | '&' -> Buffer.add_string b "&amp;"
       | '<' -> Buffer.add_string b "&lt;"
       | '>' -> Buffer.add_string b "&gt;"
       | '"' -> Buffer.add_string b "&quot;"
       | '\'' -> Buffer.add_string b "&#39;"
       | '`' when attr -> Buffer.add_string b "&#96;"
       | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

let url_component s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
       if is_unreserved c then Buffer.add_char b c
       else (Buffer.add_char b '%'; buf_add_hex2 b c))
    s;
  Buffer.contents b

(* A path hole: a component, except that a value of nothing but dots is a
   DOT SEGMENT once it fills a segment (`/users/${id}/edit` with id = `..`
   resolves to `/edit`). Percent-encoding cannot help -- the URL parser reads
   `%2e` as `.` when it removes dot segments -- so the value is replaced with
   an inert token. Mirrors esc_url_path in runtime/march_ctx_escape.c.

   [url_component] leaves `.` alone and encodes every other non-unreserved
   byte, so its output is all dots exactly when the input is. *)
let url_dot_segment_replacement = "zSoyz"

let url_path s =
  let e = url_component s in
  if e <> "" && String.for_all (fun c -> c = '.') e then
    url_dot_segment_replacement
  else e

(* Allowlist, not a javascript: denylist. Browsers strip leading whitespace and
   C0 control bytes before parsing a URL and ignore them INSIDE a scheme, so
   `  javascript:` and `java\tscript:` both defeat a prefix check — the scheme
   is extracted by skipping those bytes instead. A colon only introduces a
   scheme if everything before it is scheme-shaped, so `/a/b:c` is a path. *)
let url_scheme_is_allowed s =
  let n = String.length s in
  let sch = Buffer.create 16 in
  let rec go i =
    if i >= n then true  (* no colon at all — a relative reference *)
    else
      let c = s.[i] in
      if Char.code c <= 0x20 || Char.code c = 0x7F then go (i + 1)
      else if c = ':' then
        if Buffer.length sch = 0 then false
        else
          List.mem (Buffer.contents sch)
            [ "http"; "https"; "mailto"; "tel"; "ftp" ]
      else if c = '/' || c = '?' || c = '#' then true
      else if not ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                   || (c >= '0' && c <= '9')
                   || c = '+' || c = '-' || c = '.') then true
      else if Buffer.length sch >= 15 then false
      else (Buffer.add_char sch (Char.lowercase_ascii c); go (i + 1))
  in
  go 0

let url_whole s =
  if not (url_scheme_is_allowed s) then "about:invalid#zSoyz"
  else
    (* An allowed URL still sits in an attribute and must not close it. We must
       NOT percent-encode here, or every legitimate `?a=b&c=d` would break. *)
    html_like ~attr:true s

(* `</script` ends the element even inside a JS string literal, and U+2028 /
   U+2029 are line terminators in JS though legal in a JSON string — so a
   JSON-safe encoder is not JS-safe.

   Both quote characters are escaped NUMERICALLY rather than with a backslash.
   That matters because a JS string can live inside an HTML attribute
   (`onclick="f('${x}')"`), and a backslash-escaped quote still contains the
   quote BYTE — HTML has never heard of the backslash, so the attribute simply
   ends there. The \\u00XX spellings mean exactly the same thing to a JS parser
   and contain no quote byte at all, which makes "an escaped hole never emits a
   raw quote" hold for every escaper here without exception. (Escaping `=` is
   what kept the backslash spelling from being exploitable: a value that broke
   out of the attribute still could not write `onerror=`. Relying on a second
   line of defence for the first one's failure is not a position to stay in.) *)
let js_string s =
  let n = String.length s in
  let b = Buffer.create n in
  let i = ref 0 in
  while !i < n do
    let c = s.[!i] in
    if Char.code c = 0xE2 && !i + 2 < n
       && Char.code s.[!i + 1] = 0x80
       && (Char.code s.[!i + 2] = 0xA8 || Char.code s.[!i + 2] = 0xA9)
    then begin
      Buffer.add_string b
        (if Char.code s.[!i + 2] = 0xA8 then "\\u2028" else "\\u2029");
      i := !i + 3
    end
    else begin
      (match c with
       | '"' -> Buffer.add_string b "\\u0022"
       | '\'' -> Buffer.add_string b "\\u0027"
       | '\\' -> Buffer.add_string b "\\\\"
       | '\n' -> Buffer.add_string b "\\n"
       | '\r' -> Buffer.add_string b "\\r"
       | '\t' -> Buffer.add_string b "\\t"
       | '<' -> Buffer.add_string b "\\u003c"
       | '>' -> Buffer.add_string b "\\u003e"
       | '&' -> Buffer.add_string b "\\u0026"
       | '=' -> Buffer.add_string b "\\u003d"
       | c when Char.code c < 0x20 ->
         Buffer.add_string b "\\u00"; buf_add_hex2 b c
       | c -> Buffer.add_char b c);
      incr i
    end
  done;
  Buffer.contents b

(* A hole at a JS EXPRESSION position — `<script>var x = ${p}</script>`, or an
   `on*` handler outside any string literal. Mirrors esc_js_expr in
   runtime/march_ctx_escape.c.

   `js_string` is WRONG here and was what shipped until 2026-08-20: it escapes
   the delimiters of a literal the template never opened, so a payload made of
   nothing but identifiers, dots and parens — `alert(document.cookie)` — went
   through untouched and ran. There is no escaping that makes an arbitrary
   string safe as bare JS *code*; the only sound move is to stop it being code.

   So the escaper supplies the delimiters the template did not, and the value
   lands as a JS string literal: inert, and still readable at the far end.
   `1 < 2 && 3 > 2` becomes the string `'1 < 2 ...'` rather than the
   syntax error the old escaper produced, so this fixes the honest-input case
   as well as the hostile one.

   Single quotes. [js_string] escapes both quote characters numerically, so the
   output carries exactly two raw quote bytes — the two this function adds. In
   a `<script>` body that is simply a JS string; in a double-quoted `on*`
   attribute the `'` cannot close the attribute and nothing inside can either.
   A SINGLE-quoted `on*` attribute is rejected by the table instead, since
   these delimiters would end it.

   Code that genuinely needs to reach JS as code uses `Html.trust_js`, which
   never gets here. *)
let js_expr s = "'" ^ js_string s ^ "'"

(* CSS -- two positions, two escapers; mirrors runtime/march_ctx_escape.c.
   Both allow calls to an ALLOWLISTED set of functions. Escaping every `(` is
   safe but broke real templates: `var(--text-muted)` became
   `var\28 --text-muted\29 `, and a declaration list interpolated after a `;`
   was destroyed. A denylist of `expression(`/`url(` is not credible, so a
   function call survives only if its name is on the list. *)
let css_fn_allow =
  [ "var"; "calc"; "min"; "max"; "clamp";
    "rgb"; "rgba"; "hsl"; "hsla";
    "translate"; "translatex"; "translatey"; "translate3d";
    "scale"; "scalex"; "scaley"; "rotate"; "rotatex"; "rotatey"; "rotatez";
    "skew"; "skewx"; "skewy"; "matrix"; "matrix3d"; "perspective";
    "cubic-bezier"; "steps";
    "linear-gradient"; "radial-gradient"; "conic-gradient";
    "repeating-linear-gradient"; "repeating-radial-gradient" ]

(* A byte of a non-ASCII character is a letter to CSS, and stays as it is (a
   CSS escape names a code point, so escaping its bytes one by one would show
   other characters).  Counting it here, not only in [css_plain], keeps
   an accented letter followed by [var(] from passing as a call of the allowed [var]. *)
let css_ident_char c =
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
  || c = '-' || c = '_' || c >= '\x80'

let css_plain ~decl c =
  css_ident_char c
  || c = '#' || c = '%' || c = '.' || c = ',' || c = ' '
  || (decl && (c = ':' || c = ';'))

(* One pass: is the whole string safe-shaped? Every `(` preceded by an
   allowlisted function name, parens balanced, everything else plain. If not,
   escape EVERYTHING strictly -- a partially escaped CSS string is far harder to
   reason about than a wholly escaped one, and strict is always safe. *)
let css_is_safe_shaped ~decl s =
  let n = String.length s in
  let rec go i depth =
    if i >= n then depth = 0
    else
      let c = s.[i] in
      if css_ident_char c then begin
        let j = ref i in
        while !j < n && css_ident_char s.[!j] do incr j done;
        if !j < n && s.[!j] = '(' then
          let name = String.lowercase_ascii (String.sub s i (!j - i)) in
          if List.mem name css_fn_allow then go (!j + 1) (depth + 1) else false
        else go !j depth
      end
      else if c = ')' then (if depth = 0 then false else go (i + 1) (depth - 1))
      else if c = '(' then false
      else if not (css_plain ~decl c) then false
      else go (i + 1) depth
  in
  go 0 0

let css ~decl s =
  if css_is_safe_shaped ~decl s then s
  else begin
    let b = Buffer.create (String.length s) in
    String.iter
      (fun c ->
         if css_plain ~decl c then Buffer.add_char b c
         else (Buffer.add_char b '\\'; buf_add_hex2 b c; Buffer.add_char b ' '))
      s;
    Buffer.contents b
  end

(* CSS url(...) — safe in the intersection of URL, CSS url-token and (when the
   CSS is in a style attribute) HTML attribute value. Mirrors esc_css_url in
   runtime/march_ctx_escape.c.

   Neither existing escaper works: the CSS one mangles slashes, so a good
   url(/img/logo.png) broke; the URL one leaves `)` free to close the construct.
   Percent-encoding is right because the URL layer decodes it AFTER CSS and HTML
   have parsed, so the escape survives meaning what it said. *)
let css_url_safe c =
  is_unreserved c
  || (match c with
      | '/' | ':' | '?' | '#' | '@' | '[' | ']'
      | '!' | '$' | '&' | '*' | '+' | ',' | ';' | '=' | '%' -> true
      (* NOT safe, each for a reason: parens close or nest the url-token;
         quote and apostrophe close the CSS string or the HTML attribute;
         angle brackets are defensive; backslash starts a CSS escape; and
         space or control bytes terminate a url-token. *)
      | _ -> false)

(* [attr]: the `url(...)` is in a `style` attribute, whose character
   references the browser decodes before it parses the CSS.  `&` is then
   written `&amp;`: kept as it is, `x&#41;;position:fixed` closed the `url(`. *)
let css_url ?(attr = false) s =
  if not (url_scheme_is_allowed s) then "about:invalid#zSoyz"
  else begin
    let b = Buffer.create (String.length s) in
    String.iter
      (fun c ->
         if attr && c = '&' then Buffer.add_string b "&amp;"
         else if css_url_safe c then Buffer.add_char b c
         else (Buffer.add_char b '%'; buf_add_hex2 b c))
      s;
    Buffer.contents b
  end

let apply (e : C.escaper) s =
  match e with
  | C.EscHtml -> html_like ~attr:false s
  | C.EscAttr -> html_like ~attr:true s
  | C.EscUrlComponent -> url_component s
  | C.EscUrlWhole -> url_whole s
  | C.EscCssValue -> css ~decl:false s
  | C.EscCssDecl -> css ~decl:true s
  | C.EscCssUrl -> css_url s
  | C.EscCssUrlAttr -> css_url ~attr:true s
  | C.EscJsString -> js_string s
  | C.EscJsExpr -> js_expr s
  | C.EscUrlPath -> url_path s
  | C.EscNone -> s

let apply_id id s =
  match List.find_opt (fun e -> C.escaper_id e = id)
          [ C.EscHtml; C.EscAttr; C.EscUrlComponent; C.EscUrlWhole;
            C.EscCssValue; C.EscJsString; C.EscNone; C.EscCssDecl;
            C.EscCssUrl; C.EscJsExpr; C.EscUrlPath; C.EscCssUrlAttr ] with
  | Some e -> apply e s
  | None ->
    invalid_arg
      (Printf.sprintf
         "html_escape_ctx: unknown escaper id %d — the emitter and \
          lib/ctxesc/context.ml have diverged" id)
