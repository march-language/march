(* The March frontend is moving from OCaml to March, one piece at a time
   (selfhost/README.md).  A piece that exists in both languages is held equal
   here.

   Held equal so far:
     lib/lexer/lexer.mll  and  selfhost/lexer.march, selfhost/token.march
                          (MarchLexer, MarchToken): the same tokens, payloads
                          and positions, and the same error at the same place.
     lib/ast/ast.ml       and  selfhost/ast.march (MarchAst): `show_ty` and
                          `inspect_unprintable_ty` on generated types.  The
                          test writes a March program that builds each type
                          as a value of the March types, so it also shows
                          that those types hold what the OCaml ones hold, for
                          `ty`, `needs_elem`, `name` and the part of `expr`
                          a refinement shorthand uses.  The other node types
                          are only typechecked so far: nothing builds them.

   The test writes one transcript with the OCaml lexer (a line a token),
   compiles selfhost/lexdump.march, runs it on the same files and compares.
   The files are: every `.march` file under the corpus directories, a file
   holding every keyword of `Lexer.keyword_table`, a list of hard cases
   written by hand, and a few thousand damaged copies of small corpus files
   (a byte removed, added or changed, or the file cut short), so the error
   paths and the odd corners of strings and comments are reached.

   Not compared: a float's value.  Both sides print its source text; turning
   it into a Float is the parser's job on the March side. *)

module L = March_lexer.Lexer
module P = March_parser.Parser

(* ── What the dune rule passes ────────────────────────────────────────── *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_selfhost: %s is not set. The dune rule must pass it (see selfhost/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

(* ── The OCaml side of the transcript ─────────────────────────────────── *)

let name : P.token -> string = function
  | INT _ -> "INT" | FLOAT _ -> "FLOAT" | STRING _ -> "STRING" | BOOL _ -> "BOOL" | ATOM _ -> "ATOM"
  | LOWER_IDENT _ -> "LOWER_IDENT" | UPPER_IDENT _ -> "UPPER_IDENT" | SIGIL_PREFIX _ -> "SIGIL_PREFIX"
  | INTERP_START _ -> "INTERP_START" | INTERP_MID _ -> "INTERP_MID" | INTERP_END _ -> "INTERP_END"
  | FN -> "FN" | LET -> "LET" | DO -> "DO" | END -> "END" | IF -> "IF" | RESTRICT -> "RESTRICT"
  | MOCK -> "MOCK" | THEN -> "THEN" | ELSE -> "ELSE" | MATCH -> "MATCH" | WITH -> "WITH" | WHEN -> "WHEN"
  | TYPE -> "TYPE" | MOD -> "MOD" | ACTOR -> "ACTOR" | ON -> "ON" | SEND -> "SEND" | SPAWN -> "SPAWN"
  | STATE -> "STATE" | INIT -> "INIT" | PROTOCOL -> "PROTOCOL" | LOOP -> "LOOP" | LINEAR -> "LINEAR"
  | AFFINE -> "AFFINE" | INTERFACE -> "INTERFACE" | IMPL -> "IMPL" | SIG -> "SIG" | EXTERN -> "EXTERN"
  | AS -> "AS" | USE -> "USE" | NEEDS -> "NEEDS" | DBG -> "DBG" | DOC -> "DOC" | SUPERVISE -> "SUPERVISE"
  | STRATEGY -> "STRATEGY" | MAX_RESTARTS -> "MAX_RESTARTS" | WITHIN -> "WITHIN" | RESTART -> "RESTART"
  | BACKOFF -> "BACKOFF" | SHUTDOWN -> "SHUTDOWN" | MAY -> "MAY" | ORWORD -> "ORWORD" | ROLE -> "ROLE"
  | PERMANENT -> "PERMANENT" | TRANSIENT -> "TRANSIENT" | TEMPORARY -> "TEMPORARY"
  | ONE_FOR_ONE -> "ONE_FOR_ONE" | ONE_FOR_ALL -> "ONE_FOR_ALL" | REST_FOR_ONE -> "REST_FOR_ONE"
  | REQUIRES -> "REQUIRES" | IMPORT -> "IMPORT" | INVARIANT -> "INVARIANT" | ALIAS -> "ALIAS"
  | ONLY -> "ONLY" | EXCEPT -> "EXCEPT" | DERIVE -> "DERIVE" | SATISFY -> "SATISFY" | FOR -> "FOR"
  | IN -> "IN" | OPAQUE -> "OPAQUE" | RESOURCE -> "RESOURCE" | PFN -> "PFN" | PTYPE -> "PTYPE" | APP -> "APP"
  | ON_START -> "ON_START" | ON_STOP -> "ON_STOP" | CHOOSE -> "CHOOSE" | BY -> "BY" | OFFER -> "OFFER"
  | TEST -> "TEST" | DESCRIBE -> "DESCRIBE" | ASSERT -> "ASSERT" | SETUP -> "SETUP"
  | SETUP_ALL -> "SETUP_ALL" | ALWAYSLINEAR -> "ALWAYSLINEAR" | ALWAYSAFFINE -> "ALWAYSAFFINE" | TAG -> "TAG"
  | TRANSITIONS -> "TRANSITIONS" | VIA -> "VIA" | LPAREN -> "LPAREN" | RPAREN -> "RPAREN"
  | LBRACE -> "LBRACE" | RBRACE -> "RBRACE" | LBRACKET -> "LBRACKET" | RBRACKET -> "RBRACKET" | AT -> "AT"
  | ARROW -> "ARROW" | GETS -> "GETS" | PIPE_ARROW -> "PIPE_ARROW" | DSLASH -> "DSLASH" | EQUALS -> "EQUALS"
  | COLON -> "COLON" | COMMA -> "COMMA" | PIPE -> "PIPE" | DOTDOT -> "DOTDOT" | DOT -> "DOT"
  | PLUSPLUS -> "PLUSPLUS" | PLUSDOT -> "PLUSDOT" | MINUSDOT -> "MINUSDOT" | STARDOT -> "STARDOT"
  | SLASHDOT -> "SLASHDOT" | PLUS -> "PLUS" | MINUS -> "MINUS" | STAR -> "STAR" | SLASH -> "SLASH"
  | PERCENT -> "PERCENT" | LT -> "LT" | GT -> "GT" | EQEQ -> "EQEQ" | NEQ -> "NEQ" | LEQ -> "LEQ"
  | GEQ -> "GEQ" | AND -> "AND" | OR -> "OR" | BANG -> "BANG" | UNDERSCORE -> "UNDERSCORE"
  | QUESTION -> "QUESTION" | PROOFCAP -> "PROOFCAP" | CAP_NO_PANIC -> "CAP_NO_PANIC" | CAP_PURE -> "CAP_PURE"
  | CAP_NO_EXTERN -> "CAP_NO_EXTERN" | CAP_DETERMINISTIC -> "CAP_DETERMINISTIC"
  | CAP_NO_ALLOC -> "CAP_NO_ALLOC" | CAP_VERIFIED -> "CAP_VERIFIED" | CAP_TOTAL -> "CAP_TOTAL" | NL -> "NL"
  | EOF -> "EOF"
  (* Tokens only Token_filter makes; the lexer never returns one. *)
  | MODULE_KW -> "MODULE_KW" | ELIF -> "ELIF" | SCOPED -> "SCOPED" | INIT_PAREN -> "INIT_PAREN"
  | LPAREN_STMT -> "LPAREN_STMT" | CALC -> "CALC" | REVEAL -> "REVEAL" | FORALL -> "FORALL" | EXISTS -> "EXISTS"
  | GHOST -> "GHOST" | ENSURES -> "ENSURES"

(* A double quote, a backslash and every byte outside printable ASCII are
   written as a backslash and three decimal digits. *)
let quoted s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      if c >= ' ' && c <= '~' && c <> '"' && c <> '\\' then Buffer.add_char b c
      else Printf.bprintf b "\\%03d" (Char.code c))
    s;
  Buffer.add_char b '"';
  Buffer.contents b

(* A float prints as its source text, which is what the March token holds.
   A float token always carries its own position, also after the filter. *)
let payload src (lexbuf : Lexing.lexbuf) : P.token -> string = function
  | INT n -> Printf.sprintf " %d" n
  | FLOAT _ ->
    let a = lexbuf.lex_start_p.pos_cnum and b = lexbuf.lex_curr_p.pos_cnum in
    " " ^ String.sub src a (b - a)
  | BOOL b -> if b then " true" else " false"
  | STRING s | ATOM s | LOWER_IDENT s | UPPER_IDENT s | SIGIL_PREFIX s | INTERP_START s | INTERP_MID s
  | INTERP_END s ->
    " " ^ quoted s
  | _ -> ""

let pos (p : Lexing.position) = Printf.sprintf "%d:%d" p.pos_lnum (p.pos_cnum - p.pos_bol)

(* [filtered]: the tokens after Token_filter, which is what the parser sees.
   A position is the lexbuf's when the token is returned, as menhir reads it. *)
let ocaml_dump ~filtered path src =
  let b = Buffer.create (String.length src * 4) in
  Printf.bprintf b "== %s\n" path;
  let lexbuf = Lexing.from_string src in
  (* The lexer keeps its interpolation state in two globals. *)
  L.interp_depth := 0;
  L.interp_triple := false;
  let error at msg = Printf.bprintf b "ERROR %s %s\n" (pos at) (quoted msg) in
  let token = if filtered then March_parser.Token_filter.make L.token else L.token in
  let rec go () =
    match token lexbuf with
    | tok ->
      Printf.bprintf b "%s-%s %s%s\n" (pos lexbuf.lex_start_p) (pos lexbuf.lex_curr_p) (name tok) (payload src lexbuf tok);
      if tok <> P.EOF then go ()
    | exception L.Lexer_error msg -> error lexbuf.lex_start_p msg
    | exception L.Lexer_error_fix { msg; _ } -> error lexbuf.lex_start_p msg
    | exception March_errors.Errors.ParseError (msg, _, at) -> error at msg
  in
  go ();
  Buffer.contents b

(* ── The inputs ───────────────────────────────────────────────────────── *)

let read path = In_channel.with_open_bin path In_channel.input_all
let write path text = Out_channel.with_open_bin path (fun oc -> Out_channel.output_string oc text)

let rec march_files dir =
  Sys.readdir dir |> Array.to_list |> List.sort compare
  |> List.concat_map (fun entry ->
         let path = Filename.concat dir entry in
         if entry = "_build" || (entry <> "." && entry.[0] = '.') then []
         else if Sys.is_directory path then march_files path
         else if Filename.check_suffix entry ".march" then [ path ]
         else [])

let corpus_dirs = [ "stdlib"; "examples"; "bench"; "forge/march"; "selfhost"; "test/errors"; "test/stdlib"; "test/native"; "specs/lang" ]

(* MARCH_TEST_CORPUS=dir:dir replaces the list, for a run by hand over more
   of the repository (`MARCH_TEST_CORPUS=.` is every file in it). *)
let corpus () =
  let root = resolve "MARCH_TEST_ROOT" in
  let dirs =
    match Sys.getenv_opt "MARCH_TEST_CORPUS" with
    | None | Some "" -> corpus_dirs
    | Some dirs -> String.split_on_char ':' dirs
  in
  List.concat_map (fun d -> march_files (Filename.concat root d)) dirs

let keywords_source () =
  let words = Hashtbl.fold (fun kw _ acc -> kw :: acc) L.keyword_table [] |> List.sort compare in
  String.concat "\n" words ^ "\n" ^ String.concat " " (List.map (fun w -> w ^ "x " ^ String.capitalize_ascii w) words)

(* Deep trees: a list literal is one nested [Cons] per element.  The March
   frontend reads these on main's stack (MARCH_MAIN_STACK_MAX); on the 1 MiB
   of an ordinary green thread it died on the first two. *)
let deep_cases =
  [ "mod T do\n  fn xs() do [" ^ String.concat ", " (List.init 4000 string_of_int) ^ "] end\nend\n";
    "mod T do\n  fn x() do " ^ String.make 3000 '(' ^ "1" ^ String.make 3000 ')' ^ " end\nend\n";
    "mod T do\n  fn x() do " ^ String.concat " + " (List.init 4000 string_of_int) ^ " end\nend\n";
    "mod T do\n  fn x() do [" ^ String.concat ", " (List.init 3000 string_of_int) ^ " end\nend\n" ]

let hard_cases =
  [ "\"a${ f(\"x\") }b\"";
    "\"a${ {x: 1} }b${ y }c\"";
    "\"\"\"t ${ {x: {y: 1}} } \r\n u \r v \n w\"\"\"";
    "\"a${ \"b${c}d\" }e\"";
    "\"\"\"a${ \"b\" }c\"\"\" }";
    "\"\"\"a \\$ \\n \\\" \"\" \" x\"\"\"";
    "\"${"; "\"${}"; "\"${}\""; "\"${ } ${ } \""; "\"\"\"${}"; "\"\"\"${ }\"\" ";
    "\"\"\"\"\"\""; "\"\"\"\" \"\"\""; "\"\"\"\"\"\"\"\"";
    "\"l1\rl2\nl3\r\nl4\" x"; "\"abc"; "\"abc\\"; "\"\\q\""; "\"\\\n\""; "\"\\x4G\""; "\"\\x4\"";
    "\"\\xff\\x00\\0\\b\\f\\n\\t\\r\\\\\\\"\\$\\x41\"";
    "cap purely"; "cap pure"; "cap  \t no_panic x"; "cap no_panics"; "cap no"; "cap\nno_panic"; "capx pure";
    "cap no_extern cap deterministic cap no_alloc cap verified cap total"; "proof  cap"; "proof capture";
    "proof\ncap"; "proofs cap"; "proof cap' x"; "cap";
    "1.5e+"; "1.5e-3"; "1.5E10x"; "1.5e"; "1."; "1.x"; "1..2"; "1.2.3"; "007"; "0"; "1e5"; "12abc"; "1.0e+-3";
    "4611686018427387903"; "4611686018427387904"; "00000000000000000004611686018427387904";
    "0000000000000000000000000000000000001"; "99999999999999999999999"; "x = 4611686018427387904\ny";
    ":ok :Err :a_b' :: :a1B_ :_x :9";
    "~H\"x\" ~xml ~x_1y ~Hx ~ "; "~"; "~_";
    "{- {- -} \n"; "{-}-}"; "{- a {- b -} c -} d"; "{-\r\n-}\rx\ny"; "{-"; "{";
    "a\rb\r\nc\n\rd"; "x;y"; "#"; "a & b"; "\\\\ \\"; "_ _a a' A' _' __ a'b'c";
    "-- c"; "-- c\r\nx"; "-- c\rx"; "--"; "---> x"; "- -"; ""; " "; "\t\n";
    "\xc3\xa9"; "\"\xc3\xa9\xff\""; "x \xff"; "true false True";
    "<- <= < -> -. - |> || | == = != ! >= > .. . ++ +. + *. * /. / % @ ? , ( ) [ ] { } : && \\\\";
    "<-<=<->-.-|>|||===!=!>=>...+++.+*.*/./"; "a.b.c(1).d"; "x |> f(_)" ]

(* Inputs for the token filter: each soft keyword where it is a keyword and
   where it is a name, newlines in every kind of match body, and the
   parenthesis guard.  They need not parse; only the tokens are compared. *)
let filter_cases =
  [ (* soft keywords, kept and demoted *)
    "role Ledger needs IO\nlet role = 1\nrole.name\nf(role)";
    "init(env : T) { x: 1 }\ninit { x: 1 }\ninit\n(a)";
    "may crash C\nlet may = 1\nA -> B : T or crash do\nx or y\nor\ncrash";
    "test \"a\" do 1 end\ntest(1)\ndescribe \"d\" do end\ndescribe.x\nsetup do 1 end\nsetup()\nsetup_all do end\nsetup_all = 2";
    "restart permanent\nrestart transient\nrestart temporary\nrestart(x)\nrestart : Int";
    "backoff base 25 cap 5000 jitter 25\nbackoff(1)\nbackoff = 2\nshutdown 5000\nshutdown infinity\nshutdown brutal\nshutdown(pid)\nshutdown";
    "on Msg(x) do end\non(x)\nlet on = 1\non x";
    "loop do end\nloop label do end\nif loop do 1 else 2 end\nmatch loop do\n A -> 1\nend\nloop(1)\nloop atomic do end";
    "choose by R:\n a -> A -> B : T\n b -> stop\nend\nassert p by lemma(x)\nassert p by do end\nby(1)\nmatch by do\n _ -> 1\nend\nif by do 1 else 2 end\nby Upper";
    "opaque type T = Int\n@[opaque]\nfn f() do 1 end\nlet opaque = 1\n[opaque]\n@ [opaque]\n@[x, opaque]";
    "forall x in xs\nforall(x)\nexists y in ys\nexists = 1\nghost let x = 1\nghost fn f() do end\nghost pfn g() do end\nghost s : Set(Int)\nghost(1)\nlet ghost = 2";
    "on M() ensures state.x > 0 do end\nensures p\nensures 1\nensures !x\nensures(1)\nensures = 2\nensures \"s\"\nensures :a\nensures true\nensures 1.5\nensures X";
    "calc do\n a\n == b by h\nend\ncalc(1)\nreveal f\nreveal F\nreveal(1)\nlet reveal = 1";
    "module Foo do end\nmodule = 1\nmodule foo\nfn f(module) do module end";
    "f : scoped File.Handle -> r\nscoped affine H\nscoped linear H\nscoped x\nscoped(1)\nlet scoped = 1";
    "if a do 1 elif b do 2 else 3 end\nelsif x\nelif + 1\nelif = 2\nelif(1)\nelif\nelif !x\nelif \"s\"";
    "not p(n)\nnot(x)\nfn not(b) do b end\nnot, x\n(not)\nnot\nelse not p(n) end\nnot !x\nnot 1\nnot :a";
    (* soft keywords in a row, then a fresh token: on the line, and across
       line breaks, a string of two lines, and a lexer error *)
    "on loop(x)\non loop\n  (x)\non\nloop\n\n   (x)\nnot not not x\nrole by(1)\ntest describe\n  setup_all\n x";
    "test \"a\nb\" (c)\nnot not \"a\nb\" (c)\non loop -- c\n(d)";
    "on loop #"; "on loop\n  #"; "not not \"abc"; "on\nloop\n   \"\\q\"";
    (* a soft keyword at the very end, and before a lexer error *)
    "role"; "init"; "test"; "loop"; "not"; "ghost"; "x by"; "role #"; "init ;"; "not \"abc"; "match #"; "choose ;";
    (* match bodies *)
    "match x do\n  A -> 1\n  B -> 2\nend";
    "match x do\n\n\n  A ->\n\n    1\n\n\n  B -> 2\n\n\nend";
    "match x do\n  A ->\n    let y = 1\n    let z = y + 1\n    z\n  B -> 2\nend";
    "match x do\n  A -> f(1)\n    |> g\n  B -> 2\nend";
    "match x do\n  A -> a\n    + b\n  B when c + d > 0 -> 2\n  C when f(x) && g -> 3\nend";
    "match x do\n  | A -> 1\n  | B -> 2\nend";
    "match x do A -> 1 | B -> 2 end";
    "match x do\n  A -> 1\n\n  | B -> 2\n  | C -> 3\nend";
    "match x do\n  A -> 1\n  | B\n    -> 2\n  | C\n\n    when d\n    -> 3\nend";
    "match do\n  a > b -> 1\n  a + b == c && d -> 2\n  true -> 3\nend";
    "match do\n  a ->\n    let y = a + 1\n    y\n  b || c -> 2\nend";
    "match x do\n  A ->\n    match y do\n      C -> 1\n      D -> 2\n    end\n  B -> 2\nend";
    "match x do\n  A -> fn y -> y\n  B -> fn (a, b) ->\n    let c = a\n    c\n  C -> 3\nend";
    "match x do\n  A -> if a do 1 else 2 end\n  B -> do\n    1\n    2\n  end\n  { x: 1 } -> 3\n  (a, b) -> 4\n  [h] -> 5\n  -1 -> 6\n  :ok -> 7\n  \"s\" -> 8\n  1.5 -> 9\n  _ -> 10\nend";
    "match x do\n  A ->\n    foo(1)\n    (bar)\n    state\n    init\n    init(1)\n    loop\n    on\n    protocol\n    app\n    as\n    with\n    when\n    use\n    in\n    for\n    tag\n  B -> 2\nend";
    "match x do\n  A ->\n    y = 1\n    z do\n    let w = 2\n    if q do 1 else 2 end\n    w\n  B -> 2\nend";
    "match x do\n  A -> g(\n    1,\n    2\n  )\n  B -> [\n    1\n  ]\n  C -> { a: 1,\n    b: 2 }\nend";
    "f(match x do\n  A -> 1\n  B -> 2\nend)";
    "match x do\n  A -> 1\n  B ->\n    let r = foo(match y do\n      C -> 1\n      D -> 2\n    end)\n    r\nend";
    "match x do\n  A -> 1\n  B ->\n    foo(match y do\n      C -> 1\n      D -> 2\n    end)\n  E -> 3\nend";
    "match x do\n  A ->\n    bar(\n\n      1)\n  B -> 2\nend";
    "match x do\n  A ->\n    baz\n    foo(match y do C -> 1 end)\n  B -> 2\nend";
    "match x do\nend"; "match x do\n\nend"; "match x do end"; "match x do\n  A -> 1 end"; "match\nx do\n A -> 1\nend";
    "match (a, b) do\n  (A, B) -> 1\nend"; "match f(x) do\n A -> 1\nend"; "match x do\n A -> 1\n B -> 2"; "match x do\n A -> 1\n )";
    (* with, else arms *)
    "with a <- f(),\n     b <- g(a) do\n  a + b\nelse\n  Err(e) -> 1\n  None -> 2\nend";
    "with a <- f() do\n  a\nend\nx";
    "with a <- f() do\n  match a do\n    A -> 1\n    B -> 2\n  end\nelse\n  _ -> 0\nend";
    "f(with a <- g() do a else _ -> 1 end)"; "if a do 1 else 2 end"; "a <- b\ndo\n 1\nelse\n A -> 1\n B -> 2\nend";
    (* choose *)
    "protocol P do\n  choose by A:\n    go ->\n      A -> B : T\n      B -> A : U\n    tick: A -> B : T\n    stop -> stop\n  end\nend";
    "Chan.choose(c, x)\nchoose\nby R";
    "choose by A:\n  a -> A -> B : T\n    tick: A -> B : T\n  b ->\n    B -> A : T\nend";
    (* the parenthesis guard *)
    "f(1)(2)"; "f(1)\n(2)"; "(fn x -> x)(5)"; "f()()"; "xs[i](1)"; "f(1)\n\n(g(2))"; "Con(1)(2)"; "(a)(b)"; "((a))(b)"; "f(g(1))(2)";
    "let _ = a\n()"; "let _ = 1\n()"; "let r = { x: 1 }\n(r.x + 1)"; "let g = do 1 end\n(\"x\")"; "let s = \"a${b}c\"\n(1)";
    "x = :a\n(1)"; "x = true\n(1)"; "x = 1.5\n(1)"; "x = \"s\"\n(1)"; "x = [1]\n(2)"; "x +\n(1)"; "f(\n(1))"; "x\n(1)(2)"; "f(1) (2)";
    "f(1) -- c\n(2)"; "f (1)"; "1(2)"; "f(1)[2](3)"; "f(1).g(2)"; "(1)\n(2)\n(3)"; ")(" ; "f(1))(2)";
    "match x do\n  A -> f(1)\n  (a, b) -> 2\nend"; "match x do\n  A -> 1\n  (a, b) -> 2\nend" ]

(* Whole modules for the formatter, each for a rule the corpus reaches
   rarely: where a line breaks at 80 columns, a comment inside a declaration
   (that declaration is copied as written), parentheses a pipe stage needs. *)
(* A bare carriage return, a line break to the lexer everywhere but in a
   plain string.  The interior comments make the formatter copy each function
   from the source by line number. *)
let bare_cr_cases =
  let m mid = "mod T do\n\n  fn f(x) do\n    -- one\n" ^ mid ^ "    -- two\n    g(x)   -- three\n  end\n\n  fn z() do 1 end\nend\n" in
  [ m "    g(1)\r    g(2)\n";
    m "    g(1)\r\r\n    g(2)\r\n";
    m "    -- c\r    g(2)\n";
    m "    {- a\r {- \r -} b\r -}\r    g(\"\r\")\n";
    (* The comment is over at the break: this string keeps its byte. *)
    m "    -- c\r    g(\"\r\")\n";
    (* Still a comment after the inner one closes: the quote opens nothing. *)
    m "    {- {- a -} \" \r -}\n    g(2)\n";
    m "    g(\"\"\"a\rb \\${ \r ${h(1,\r 2)} \r\"\"\")\n";
    m "    g(\"a${h(\"x\",\r1)}\rb\")\r    g(2)\n";
    m "    g(\"a${h({ a: 1 })}\rb\")\n    g(\"\\\"\r\")\n";
    m "    g(\"a${h({ a: { b: 1 } },\r 2)}\rb\", \"\\${\r}\")\n";
    String.map (fun c -> if c = '\n' then '\r' else c) (m "    g(1)\n") ]

let format_cases =
  bare_cr_cases @
  [ "mod T do\n  fn big(x) do\n    match x do\n      2.0e400 -> -1.0e999\n      _ -> 1.5\n    end\n  end\nend\n";
    (* Seven forms the formatter once refused: each printed as text that did
       not parse, or parsed to another program. *)
    {|mod T do
  fn c1(xs) do [x * 2 for x in xs] end
  fn c2(xs) do [a for (a, _) in xs, a > 0] end
  fn c3(xs) do [fn y -> y + x for x in xs, x > 0 && ok(x)] end
  fn c4(xs) do [[y for y in ys, y != x] for (x, ys) in xs] end
  fn c5(xs) do total([x for Some(x) in [f(y) for y in xs]], [x for _ in xs]) ++ [1] end
  fn c6(xs) do List.map(xs, fn x -> x * 2) end
  fn c7(xs) do List.map(List.filter(xs, fn x -> x > 0), fn x -> x) end
  fn c8(xs) do [__celem for __celem in xs] end
  fn c10(xs) do [x for x in xs].size + [x for x in xs, x > 0].head end
  fn c9(first_list_of_values, second_list_of_values) do [combine_two(a, b) for (a, b) in zip_them(first_list_of_values, second_list_of_values), a != b] end
end|};
    {|mod T do
  fn s1(p) do spawn(Worker) end
  fn s2(p) do spawn(Worker, 1, p) end
  fn s3(p) do spawn(worker, 1) end
  fn s4(p) do spawn(Worker(1, p)) end
  fn s5(p) do spawn(Worker, [x for x in p], spawn(Other, 2)) end
  fn s6(p) do spawn(Mod.Worker) end
end|};
    {|mod T do
  type A = B | C(Int, a -> b needs c) | :d | :e(Int)
  type Status = :ok | :error(String) | :a_much_longer_atom_name(Int, Int) | :another_long_atom_name(String, String) | Plain
  always_linear type L = :open | :closed(Int)
  type E = {}
  ptype R = { a : Int, linear b : T, affine c : T }
  tag Phantom
  use A.B.*
  use A.{f, g}
  use A.{}
  use A.B.f
  import A.{B, c}
  import A.{b, c}
  import A.B.{C}
  import A.B, only: [f, g]
  import A, except: [f]
  sig S do
    type T a b
    type U
    type V a
    fn f : Int -> Int
  end
end|};
    {|mod T do
  @[local_delivery(Ok(1))]
  @[stdlib_internal("use X")]
  @[stdlib_internal]
  fn a1() do 1 end
  @[stdlib_internal]
  @[stdlib_internal("use X")]
  @[no_warn_recursion]
  @[stdlib_internal("use Y")]
  fn a2() do 1 end
  @[decreases(n, m)]
  @[decreases(m)]
  fn a3(n, m) do 1 end
  fn b1[a : Eq, b : Ord](x : a) : a needs c do x end
  pfn b2[s : ConnState](x : s) do x end
  fn b3[a : Eq](0, y : a) do y end
  fn b3[a : Eq](n, y : a) when n > 0 do y end
  doc "bounded"
  @[no_warn_recursion]
  fn b4[a : Show](x : a) : String do b4(x) end
end|};
    {|mod T do
  fn g(xs) do
    match build_it(first_argument_abcd, { name: "x", size: 12345678, flag: true }) do
      Nil -> 0
      _ -> 1
    end
  end
  fn g2(xs) do
    match build_it(first_argument_number_one, { name: "x", size: 12345678, flag: true }) do
      Nil -> 0
      _ -> 1
    end
  end
end|};
    {|mod T do
  fn h(xs) do
    xs |> List.map(fn x -> x + 1) |> (fn ys -> List.length(ys)) |> pick(first_argument_here, second_argument_here)
  end
  fn k(xs) do
    some_long_value_name_number_one |> (if flag_number_one do first_function else second_function end) |> third
  end
  fn short(xs) do xs |> (fn ys -> ys) |> third end
end|};
    {|-- a header

-- a second header
mod T do
  -- above f
  fn f(x) do
    -- inside f: this declaration is copied
      let y = x + 1   -- trailing
    y
  end
  {- a block
     comment -}
  fn g(x) do x end

  -- before the end
end
-- a trailer
|};
    {|mod T do
      fn f(x) do
        {- inside f, so f is copied
      and this line starts in a block comment -}
        let s = """
    text
        """
        x
      end
end|};
    {|mod T do
  import A.B
  import C, only: [d, e]
  use F
  alias G.H, as: I
  needs IO.Console
  cap no_panic
  fn f() do 1 end
  let x = 2
  let y = 3
end|};
    {|mod T do
  type Colour = Red | Green | Blue
  type Shape = Circle(Float) | Rectangle(Float, Float) | Triangle(Float, Float, Float) | Polygon(List(Float))
  type P = { x : Int, y : Int }
  type LongRecord = { first_field_name : String, second_field_name : Int, third_field_name : List(String) }
  ptype Q = A(Int) | B
  resource Handle
  type Pos = { n : Int | n > 0 }
end|};
    {|mod T do
  doc "one line"
  fn a(x : Int, y : Int \\ 2) : Int when x > 0 do x + y end
  doc """
  several
  lines
  """
  @[inline]
  pfn b(0) do 0 end
  pfn b(n) do n * 2 end
  fn c(f : Int -> Int needs IO.Console) : (Int -> Int) do f end
end|};
    {|mod T do
  fn f() do
    let a = 1.0
    let b = 0.1
    let c = 1.5e10
    let d = 123456789.125
    let e = 1e-7
    let s = "tab\there \"q\" \\ back"
    let t = :atom
    let u = -3
    let w = [1, 2, 3]
    let z = (1, "two", 3.0)
    a +. b
  end
end|};
    {|mod T do
  fn f(x) do
    if x > 0 do 1 else 0 end
  end
  fn g(x) do
    if some_long_condition_name(x, first_argument_here) && another_condition(x) do first_result(x) else second_result(x) end
  end
  fn h(x) do
    if x > 0 do 1 else if x < 0 do -1 else 0 end end
  end
  fn k(x) do
    let r = if x do
      let y = 1
      y
    else
      2
    end
    r
  end
end|};
    {|mod T do
  fn f(xs) do
    let total = List.fold_left(xs, 0, fn (acc, x) -> acc + x)

    let named = List.map(xs, fn x ->
      let y = x + 1
      y * 2)
    let long = some_function_with_a_long_name(first_argument_value, second_argument_value, third_arg)
    let rec = { name: "a name that is fairly long", size: 1234567890, other: [1, 2, 3], more: true }
    total + List.length(named)
  end
end|};
    {|mod T do
  actor Counter do
    state { value : Int, name : String }
    init do { value: 0, name: "c" } end
    on Increment(n : Int) do { state with value: state.value + n } end
    on Reset() do
      { state with value: 0 }
    end
  end
  interface Show(a) do
    fn show : a -> String
  end
  impl Show(Int) do
    fn show(x) do int_to_string(x) end
  end
  test "adds" do
    assert(1 + 1 == 2)
  end
end|};
    {|mod T do
  fn f(x) do
    match x do
      Some(v) when v > 0 ->
        let y = v + 1
        y
      Some(_) | None -> 0
    end
  end
  fn g(a, b) do a ++ " some long text number one " ++ b ++ " some long text number two " ++ a ++ " three" end
  fn h(a) do not a || (a && true) end
  fn i(a) do (a + 1) * 2 - a / 3 % 4 end
end|} ]

(* A damaged copy: a byte removed, added or changed, or the text cut short. *)
let interesting = "\"\"\\\\$${{}}--;;\r\r\n\n~:..0019eE+ \t&|'_x\xff\xc3<>=!*/"

let damage rng src =
  let n = String.length src in
  let at = if n = 0 then 0 else Random.State.int rng n in
  let c = String.make 1 interesting.[Random.State.int rng (String.length interesting)] in
  match Random.State.int rng 4 with
  | 0 -> String.sub src 0 at ^ String.sub src (min n (at + 1)) (n - min n (at + 1))
  | 1 -> String.sub src 0 at ^ c ^ String.sub src at (n - at)
  | 2 -> String.sub src 0 at ^ c ^ String.sub src (min n (at + 1)) (n - min n (at + 1))
  | _ -> String.sub src 0 at

(* Programs for the corners of the grammar that the repository's own files
   reach rarely or never.  Each is the body of a module.  A case OCaml
   rejects is still a case: the two parsers must agree on that too. *)
let parser_cases =
  [ (* expressions *)
    "fn big() do (1.0e999, -1.0e999) end";
    "fn f(x) do ? end\nfn g(x) do ?later end\nfn h(x) do ?\nx end";
    "fn f(a, b) do a == b end\nfn g(a, b) do a != b && a < b || a >= b end";
    "fn g(a, b, c) do a == b == c end";
    "fn f(a, b) do a - -b * !a end\nfn g(a) do a\n- 1 end";
    "fn f(a) do a |> g |> h(1) || a && b end";
    "fn f(a) do a +. 1.5 -. 2.0e3 *. a /. 1.0 ++ \"s\" % 2 end";
    "fn f(a) do g(if a then 1 else 2, 3) end";
    "fn h(a) do if a then 1 else 2 end";
    "fn f(xs) do g(xs, fn x ->\n  let y = x\n  h(y)\n  y) end";
    "fn f(xs) do g(fn -> 1, fn _ -> 2, fn (a, b : Int, linear c : T) -> a) end";
    "fn f(xs) do g(fn x ->\n  affine let y = x\n  y) end";
    "fn f(xs) do\n  let k = fn x ->\n    let a = x\n    let? b = a\n    let* c = b\n    linear let d = c\n    ghost let e = d\n    e\n  k\nend";
    "fn f(xs) do [x * 2 for x in xs] end\nfn g(xs) do [a for (a, _) in xs, a > 0] end\nfn h() do [] end\nfn i() do [1, 2, 3] end";
    "fn f(s) do { s with a: 1, b: 2 } end\nfn g() do { a: 1, tag: 2 } end\nfn h(state) do { state with n: state.n } end";
    "fn f(n) do \"a${n}b${ g(n) }\" end\nfn g(n) do ~H\"x\" end\nfn h(n) do ~H\"x${n}y\" end\nfn i(n) do \"${n}\" end";
    "fn f(p) do spawn(Worker) end\nfn g(p) do spawn(Worker, 1, p) end\nfn h(p) do spawn(worker, 1) end";
    "fn i(p) do spawn(f(p), 1) end";
    "fn f(p) do send(p, Msg(1)) end\nfn g() do dbg() end\nfn h(x) do dbg(x) end";
    "fn f(x) do :ok end\nfn g(x) do :error(x, 1) end\nfn h(x) do :a.b end";
    "fn f(x) do A.B.c(x) end\nfn g(x) do x.send(1) end\nfn h(x) do Chan.choose(x) end\nfn i(x) do x.offer end\nfn j(x) do Foo(x) end\nfn k() do Foo end\nfn l() do Foo() end";
    "fn f(x) do f(x)(1) end";
    "fn f(x) do f(x).y end";
    "fn f(x) do (x) end\nfn g(x) do (x, 1) end\nfn h() do () end\nfn i(x) do\n  x\n  (x, 2)\nend";
    "fn f(x) do\n  match do\n    x > 1 -> 1\n    _ -> 2\n  end\nend\nfn g(x) do match do | x -> 1 | _ -> 2 end end";
    "fn f(x) do\n  match x do\n    1 | 2 | 3 -> 1\n    Some(y) as z when y > 0 -> 2\n    A.B(q) -> 3\n    :ok(v) -> 4\n    :none -> 5\n    -1 -> 6\n    -1.5 -> 7\n    { a, b: c } -> 8\n    [] -> 9\n    [a, b] -> 10\n    (a, b) -> 11\n    \"s\" -> 12\n    true -> 13\n    _ -> 14\n  end\nend";
    "fn f(x) do\n  with Ok(a) <- g(x), Ok(b) <- h(a) do\n    a + b\n  else\n    Err(e) -> 0\n    _ -> 1\n  end\nend\nfn g(x) do with Ok(a) <- x do a end end";
    "fn f(x) do restrict IO.Console, x do g() end end\nfn g(x) do mock IO.Clock, x with h do g() end end";
    "fn f(x) do\n  fn inner(a, b : Int, (c, d), e \\\\ 1) : Int do a end\n  inner(1, 2, (3, 4))\nend";
    "fn f(x) do do\n  let a = 1\n  a\nend end";
    "fn f(x) do\n  let? a = g(x)\n  let* b = h(a)\n  let c : Int = b\n  linear let d = c\n  affine let e = d\n  c\nend";
    "fn f(x) do\n  let? a = g(x)\nend";
    (* proofs *)
    "fn f(x) do\n  assert x > 0\n  assert x > 0 by lemma(x)\n  assert assert x by h\n  assert x by witness = 3\n  x\nend";
    "fn f(x) do\n  assert x by other = 3\n  x\nend";
    "fn f(x) do\n  reveal g\n  reveal A.g\n  with fuel(g, 4) do x end\nend";
    "fn f(x) do\n  with gas(g, 4) do x end\nend";
    "fn f(x) do\n  calc do\n    x + 1\n    == 1 + x by comm(x)\n    <= 2 + x\n    < 3 + x\n    >= x\n    > 0\n  end\nend";
    "fn g(x) do calc do x end end";
    "fn f(xs) do forall i in 0..len(xs), nth(xs, i) > 0 end\nfn g(xs) do exists x in elts(xs), x > 0 end\nfn h(m) do forall k in keys(m), k > 0 end";
    "fn i(m) do forall k in m, k > 0 end";
    (* types *)
    "fn f(x : {Int | _ > 0}) : {v : Int | v != 0} do x end\nfn g(x : {Int | _ >= 0 else \"neg\" && _ < 9 else \"big\"}) : Int do x end\nfn h(x : {Int | _ >= 0 && _ < 5 else \"m\"}) : Int do x end";
    "fn f(k : a -> Bool[p], xs : List(a)) : List(a[p]) do xs end\nfn g(k : a -> b -> Bool[p]) : Int do 1 end\nfn h(k : ({x : Int | x > 0}) -> ({y : Int | y > x}) -> Bool[p]) : Int do 1 end";
    "fn f(k : (a, b) -> Bool[p]) : Int do 1 end";
    "fn f(k : () -> Bool[p]) : Int do 1 end";
    "fn f(k : ({Int | _ > 0}) -> Bool[p]) : Int do 1 end";
    "fn f(k : ({x : Int | x > 0}) -> ({x : Int | x > 1}) -> Bool[p]) : Int do 1 end";
    "fn f(k : a -> b needs c, g : a -> b -> c needs (c, IO.Console), h : (T needs ()), i : List(a -> b needs IO.FileRead(\"/x\"))) : Int do 1 end";
    "fn f(a : linear T, b : affine scoped T, c : scoped linear T, d : A.B.C, e : A.B(Int), f : A.B[p], g : { x : Int, y : a -> b needs c }, h : (Int, a), i : ()) : Int do 1 end";
    "type V(a, n) = Cons2(a, V(a, n))\ntype N = Z(Vec(a, n + 1 * 2), 3)";
    (* declarations *)
    "type A = B | C(Int, a -> b needs c) | :d | :e(Int)\nopaque type O = P | Q\nptype R = { a : Int, linear b : T, affine c : T }\ntype E = {}\nopaque type S = { a : Int }\ntag T";
    "always_linear type L = M(Int)\nalways_linear opaque type L2 = M2\nalways_linear type L3 = { a : Int }\nalways_affine type F = G\nalways_affine opaque type F2 = G2\nalways_affine type F3 = { a : Int }";
    "always_linear opaque type L = { a : Int }";
    "type Pos = {Int | _ > 0}\nptype P2 = {v : Int | v > 0}\ntype Vec(a, n : Int) = {List(a) | len(_) == n}";
    "type V(a, n : Int) = A | B";
    "opaque type Pos = {Int | _ > 0}";
    "derive Eq, Show for T\nsatisfy Eq, Ord for A, B";
    "use A\nuse A.B.*\nuse A.{f, g}\nuse A.B.f\nuse A.{}\nimport A\nimport A.B\nimport A.B, only: [f, g]\nimport A, except: [f]\nimport A.{B, c}\nalias A.B.C, as: D\nalias A.B as E\nalias A.B";
    "needs IO.Console, IO.FileRead(\"/etc\"), IO.NetConnect(\"h\", methods(get, head), no_redirects), IO.NetConnect(no_redirects), IO.Mut(\"a\", \"b\"), IO.Registry(prefix(\"w.\"))";
    "needs IO.Mut(\"\", \"b\")";
    "needs IO.Mut(\"a;b\")";
    "needs IO.Registry(prefix(w))";
    "needs IO.NetConnect(methods(\"get\"))";
    "needs IO.Mut(name(\"b\"))";
    "proof cap Live\nproof cap Live2 with SessionOps\ncap no_panic\ncap pure\ncap no_extern\ncap deterministic\ncap no_alloc\ncap verified\ncap total";
    "doc \"d\"\nfn f() do 1 end\ndoc \"e\"\n@[inline]\n@[no_alloc(warn)]\npfn g() do 1 end\n@[no_alloc(transient)]\n@[opaque]\n@[decreases(n, m)]\n@[deprecated(\"use g\")]\n@[reflect(fuel: 3)]\n@inline(always)\n@x(transient)\nfn h(n, m) do 1 end";
    "@[no_alloc(bogus)]\nfn f() do 1 end";
    "@[deprecated]\nfn f() do 1 end";
    "@[deprecated(g)]\nfn f() do 1 end";
    "@[foo(1 + 2)]\nfn f() do 1 end";
    "@[foo(A.b)]\nfn f() do 1 end";
    "@[reflect(gas: 3)]\nfn f() do 1 end";
    "@[local_delivery(1, 2)]\nfn f() do 1 end";
    "@[local_delivery(Ok(1))]\n@[stdlib_internal(\"use X\")]\n@[stdlib_internal]\nfn f() do 1 end";
    "doc \"d\"\ntype T = A";
    "@[deprecated(\"x\")]\ntype T = A";
    "ghost fn f(ghost n : Int, linear a : T, affine b : T, c \\\\ 1, d : Int \\\\ 2) : Int needs IO.Console, c, () when n > 0 do n end\nghost pfn g() do 1 end";
    "fn f[a : Eq, b : Ord](x : a) : a needs c do x end\nfn send(x) do x end";
    "fn f(0) do 0 end\nfn f(n) do n end\nfn g() do 1 end";
    "fn f(0) do 0 end\nfn g() do 1 end\nfn f(n) do n end";
    "fn f(0) needs IO.Console do 0 end\nfn f(n) needs IO.Clock do n end";
    "fn f(0) needs IO.Console do 0 end\nfn f(n) : Int needs IO.Console do n end\nfn f(m) do m end";
    "let x = 1\nlet (a, b) : (Int, Int) = (1, 2)";
    "mod A.B.C do\n  fn f() do 1 end\n  mod D do end\nend";
    "actor Counter do\n  state { n : Int, linear h : T }\n  init { n: 0 }\n  mailbox 100 drop_old\n  migrate old -> { n: old.n }\n  supervise do\n    strategy one_for_all\n    max_restarts 3 within 60\n    backoff base 10 cap 500 jitter 5%\n    Worker w restart transient shutdown 100\n    Worker v(1, 2) shutdown infinity restart temporary\n    Worker u shutdown brutal\n    Worker t\n  end\n  on Inc(n : Int, m) ensures state.n > 0 do { state with n: n } end\n  on_stop do () end\n  on Get() do state end\nend";
    "actor A do\n  state { n : Int }\n  init(a : Int, b : T) { n: a }\n  on M() do state end\nend\nactor B do\n  state { }\n  init() { n: 0 }\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  mailbox 10 drop_new\n  mailbox 10 drop_new\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  mailbox 10 bogus\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  on_stop do () end\n  on_stop do () end\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    max_restarts 1 within 1\n    backoff jitter 5%\n  end\nend\nactor B do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    max_restarts 1 within 1\n    backoff cap 90\n  end\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy rest_for_one\n    max_restarts 1 within 1\n    backoff base 10 base 20\n  end\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    max_restarts 1 within 1\n    backoff cap 5 base 20\n  end\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    max_restarts 1 within 1\n    backoff base 10%\n  end\nend";
    "actor A do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    max_restarts 1 within 1\n    W w restart permanent restart transient\n  end\nend";
    "@invariant(state.n >= 0)\nactor A do\n  state { n : Int }\n  init { n: 0 }\nend\n@invariant(state.n >= 0)\n@[remote]\n@[compat(v1)]\n@[stdlib_internal]\nactor B do\n  state { n : Int }\n  init { n: 0 }\nend\n@[remote]\n@[compat(v2)]\nactor C do\n  state { n : Int }\n  init { n: 0 }\nend";
    "@[no_alloc]\nactor A do\n  state { n : Int }\n  init { n: 0 }\nend";
    "@[deprecated(\"x\")]\nactor A do\n  state { n : Int }\n  init { n: 0 }\nend";
    "@[endpoints]\nprotocol P do\n  role A needs IO.Console, IO.Net.Connect\n  may crash A, B\n  A -> B : Req(String)\n  item: B -> A : Int\n  A -> B : Int or crash do\n    B -> A : Int\n  end\n  it: A -> B : Int or crash do end\n  loop do\n    A -> B : Int\n    choose by A:\n      more -> A -> B : Bool\n      done -> A -> B : Bool\n              stop\n    end\n  end\n  loop atomic do\n    stop\n  end\n  choose by B: | a -> stop | b -> stop end\nend";
    "@[other]\nprotocol P do\nend";
    "protocol P do\n  halt\nend";
    "protocol P do\n  loop fast do end\nend";
    "protocol P do\n  may fail A\nend";
    "interface Ord(a) requires Eq(a), A.Show(a) do\n  fn cmp : a -> a -> Int\n  fn lt : a -> a -> Bool needs IO.Console, A.B do x end\n  fn pure : a -> a needs ()\n  @[lemma]\n  fn refl(x : a) : {Unit | cmp(x, x) == 0}\nend";
    "interface I(a) do\n  @[other]\n  fn law(x : a) : Int\nend";
    "impl A.Ord(List(a)) when Ord(a), Eq(a) do\n  fn cmp(x, y) do 0 end\n  @[lemma]\n  fn refl(x) do () end\n  fn cmp(z) do 1 end\nend\nimpl Eq(Int) do end";
    "sig S do\n  type T a b\n  type U\n  fn f : Int -> Int\nend";
    "extern \"libc\" : Cap(LibC) do\n  fn malloc(n : Int) : Int\n  blocking raises fn read(consume h : T, n : Int) : Int = \"c_read\"\nend\nresource Hasher";
    "extern \"libc\" : Cap(LibC) do\n  fast fn f() : Int\nend";
    "extern \"libc\" : Cap(LibC) do\n  fn f(borrow h : T) : Int\nend";
    "transitions H do\n  Conn: Closed -> Open via open_conn\n  Conn: Open -> Closed via close\nend";
    "app MyApp do\n  on_start do () end\n  on_stop do () end\n  Supervisor.spec(:one_for_one, [])\nend\napp B do\n  1\nend";
    "test \"t\" do assert true end\ndescribe \"d\" do\n  test \"u\" do 1 end\n  describe \"e\" do end\nend\nsetup do 1 end\nsetup_all do 2 end";
    "describe \"d\" do\n  fn f() do 1 end\nend" ]

(* Rejected programs, one for each kind of diagnostic `Parse.module_` gives
   that the corpus and the damaged copies reach rarely or never: an `error`
   production of the grammar, an action that raises, a refinement of
   `Parse.run`.  Each is a whole file. *)
let error_cases =
  let m body = "mod T do\n" ^ body ^ "\nend\n" in
  [ (* error productions *)
    m "app Shop\n  x\nend";
    m "fn f() do\n  let? x 1\n  x\nend";
    m "fn f() do\n  let* x 1\n  x\nend";
    m "fn f() do\n  let x 1\n  x\nend";
    m "let x 1";
    m "fn f() do\n  fn g(a) a end\n  g\nend";
    m "fn f(a) a end";
    m "pfn f(a) a end";
    m "fn f(xs : {List(Int) | forall x x > 0}) do xs end";
    m "fn f(x) do\n  match x do\n    1 2\n  end\nend";
    m "fn f() do\n  fn (a, b) a + b\nend";
    m "fn f() do\n  fn x x\nend";
    m "fn f(x) do if x do 1 else 2 2 end";
    m "fn f(x) do\n  g(if x do 1 end)\nend";
    m "fn f(x) do if x do 1 elif x do 2 else 3 end end";
    m "fn f(x) do if x then 1 else 2 end";
    m "fn f(x) do g(fn y -> if x then 1 else 2) end";
    m "fn f(x) do if x 1 else 2 end end";
    m "fn f(x) do\n  match x do\n    1 -> 2\n  )\nend";
    m "fn f(x) do match x 1 -> 2 end end";
    m "impl Show do\n  fn show(x) do x end\nend";
    m "actor A do\n  state { n : Int }\n  init(env) { n: 0 }\nend";
    m "interface Show do\n  fn show: a -> String\nend";
    m "mod Inner\n  fn f() do 1 end\nend";
    "mod T do\nend\nfn f() do 1 end\n";
    "mod T\nfn f() do 1 end\nend\n";
    "fn f() do 1 end\n";
    "module T do\nend\n";
    m "module Inner do\nend";
    m "test \"t\" assert true end";
    m "test t do assert true end";
    m "type T A | B";
    m "actor A\n  state { n : Int }\nend";
    (* actions that raise *)
    m "actor A do\n  state { n : Int }\n  init { n: 0 }\n  mailbox 10 keep_new\nend";
    m "actor A do\n  state { n : Int }\n  init { n: 0 }\n  inbox 10 drop_old\nend";
    m "actor A do\n  state { n : Int }\n  init { n: 0 }\n  mailbox 10 drop_old\n  mailbox 20 drop_new\nend";
    m "actor A do\n  state { n : Int }\n  init { n: 0 }\n  on_stop do 1 end\n  on_stop do 2 end\nend";
    m "actor S do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy all_at_once\n    child w : W\n  end\nend";
    m "actor S do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    child w : W restart permanent restart transient\n  end\nend";
    m "actor S do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    child w : W shutdown soon\n  end\nend";
    m "actor S do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    child w : W restart sometimes\n  end\nend";
    m "actor S do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    backoff 100..50\n    child w : W\n  end\nend";
    m "actor S do\n  state { n : Int }\n  init { n: 0 }\n  supervise do\n    strategy one_for_one\n    backoff 100..500 jitter 30 jitter 40\n    child w : W\n  end\nend";
    m "@[no_alloc(sometimes)]\nfn f() do 1 end";
    m "@[deprecated]\nfn f() do 1 end";
    m "@[deprecated(\"x\")]\nmod Inner do\nend";
    m "@[inline]\nprotocol P do\n  A -> B : Ping\nend";
    m "@[no_alloc]\nactor A do\n  state { n : Int }\n  init { n: 0 }\nend";
    (* an invariant goes before an actor and nothing else *)
    m "@invariant(n >= 0)\nactr A do\n  state { n : Int }\n  init { n: 0 }\nend";
    m "@invariant(n >= 0)\n@[remote]\nactr A do\n  state { n : Int }\n  init { n: 0 }\nend";
    m "@invariant(n >= 0)\nfn f() do 1 end";
    m "doc \"x\"\ntype T = A";
    m "fn f(0) do 1 end\nfn g() do 2 end\nfn f(n) do 3 end";
    "mod T do\nfn f(0) do 1 end\ntype X = A\nfn f(n) do 3 end\nend\n";
    m "protocol P do\n  A -> B : Ping\n  maybe A -> B : Pong\nend";
    m "extern \"c\" : Cap(LibC) do\n  fn f(take x : Int) : Int\nend";
    m "fn f() do\n  let? x : Int = g()\n  x\nend";
    m "fn f() do\n  let* x:Int = g()\n  x\nend";
    m "fn f() needs Net.Http(\"\", \"b\") do 1 end";
    m "fn f() needs IO.Registry(prefixed(\"w\")) do 1 end\nfn g() needs IO.Registry(prefix(w)) do 1 end";
    m "fn f() do spawn(g(), 1) end";
    m "type Vec(a, n : Int) = Cons(a)";
    (* the refinements of Parse.run *)
    m "fn f(x : Int) -> Int do x end";
    m "fn f(x : Int) {\n  x\n}";
    m "fn f(x : Int) {\n  x";
    m "type T = | A | B";
    m "fn f() do g(1, 2,) end";
    m "fn f() do\n  g(1,\n    2,\n  )\nend";
    m "fn f() do [1, 2,] end";
    m "fn f() do\n  1 +\nend";
    m "fn f(xs) do\n  xs |>\nend";
    m "def f() do 1 end";
    m "defp f() do 1 end";
    m "function f() do 1 end";
    m "fn f() do\n  g(1, (2\n  h()\nend";
    m "fn f() do\n  g([1, 2\n  h()\nend";
    m "fn f() do\n  g((1, [2)\n  h()\nend";
    m "fn f() do 1 end\nend";
    m "fn f() do 1 end\n  end  ";
    m "fn f(x) do\n  if x do\n    1\n  else\n    2\nend\nfn g() do 1 end";
    m "fn f(x) do\n  if x do 1 else if x do 2 else 3 end\nend\nfn g() do 1 end";
    m "fn f(x) do\n  match x do\n    1 -> 2\nend\n\n\nfn g() do 1 end";
    "mod T do\nfn f(x) do\n  match x do\n    1 -> 2\n  end\n";
    "mod T do\n  fn f(x) do\n    match x do\n      1 -> 2\n  end\nend\n";
    m "fn f(x) do\n  choose by x do\n    1 -> 2\nend";
    m "fn f() do \"abc\nend";
    m "fn f() do \"abc\n  g(\"d\")\n  h(e)\nend";
    m "fn f() do \"a ${g(\"b\")} c\nend";
    m "fn f() do \"\"\"abc\nend";
    m "fn f() do 1; 2 end";
    m "fn f() do\n  g();\n  2\nend";
    m "fn f() do\n    g() ;  h()\n  end";
    m "fn f() do 99999999999999999999 end";
    m "fn f() do g(1)(2) end";
    m "fn f() do 'a' end";
    m "fn f() do {- never closed\nend";
    (* how wide the caret of the generic error is *)
    m "fn f() do ) end";
    m "fn f() do [1 \"abc\"] end";
    m "fn f() do [1 \"\"\"abc\"\"\"] end";
    m "fn f() do [1 \"a ${x} b\"] end";
    m "fn f() do \"a ${x y} b\" end";
    m "fn f() do \"a ${x} b ${)} c\" end";
    m "fn f() do \"a ${x.} b\" end";
    m "fn f() do \"\"\"a ${x.} b\"\"\" end";
    m "fn f() do \"a ${x.} b ${y} c\" end";
    m "fn f() do \"\"\"a ${x} b ${y.} c\"\"\" end";
    (* stopped at a line break: the open constructs are those of the token before it *)
    m "fn f() do\n  fn\n  g\nend";
    m "fn f(x) do\n  match x do\n    1 -> fn\n    2 -> 3\n  end\nend";
    m "fn f() do\n  let g = fn\n  g\nend";
    m "fn f() do\n  let y = 1 + needs\n  2\nend";
    m "fn f() do\n  1\nend\nfn\n";
    "mod T do\nfn f(x) do\n  if x do\n    1\n  else\n    2\nend\npfn\n";
    m "fn f() do\n  let x\n  1\nend";
    m "fn f() do [1 2.5e3] end";
    m "fn f() do [1 :atom] end";
    m "fn f() do [1 Some.thing] end";
    m "fn f() do [1 some_name] end";
    m "fn f() do [1 match] end";
    m "fn f() do -> end";
    m "fn f() do\r\n  1 +\r\nend";
    m "fn f() do\r\n  )\r\nend";
    "mod T do\r\nfn f() do 1 end\r\n";
    "mod T do fn f() do 1 end";
    "";
    "\n\n";
    "-- only a comment\n" ]

let damaged_count = match Sys.getenv_opt "MARCH_TEST_DAMAGED" with Some n -> int_of_string n | None -> 3000

(* Set by a failing case, so the inputs it names are still there to look at. *)
let failed = ref false

(* ── Running the March side ───────────────────────────────────────────── *)

let scratch =
  lazy
    (let dir = Filename.concat (Filename.get_temp_dir_name ()) (Printf.sprintf "march-selfhost-test-%d" (Unix.getpid ())) in
     ignore (Sys.command (Printf.sprintf "rm -rf %s && mkdir -p %s/home %s/in" (Filename.quote dir) (Filename.quote dir) (Filename.quote dir)));
     Unix.putenv "HOME" (Filename.concat dir "home");
     Unix.putenv "MARCH_RUNTIME_DIR" (resolve "MARCH_TEST_RUNTIME_DIR");
     Unix.putenv "MARCH_STDLIB" (resolve "MARCH_TEST_STDLIB_DIR");
     Unix.putenv "MARCH_LIB_PATH" (resolve "MARCH_TEST_SELFHOST_DIR");
     dir)

let sh dir fmt = Printf.ksprintf (fun cmd -> Sys.command (Printf.sprintf "cd %s && %s" (Filename.quote dir) cmd)) fmt

(* Every input as (group, path, source).  Generated inputs are written to
   the scratch directory, so the March program reads them as files too. *)
let inputs =
  lazy
    (let dir = Lazy.force scratch in
     let files = List.map (fun p -> ("corpus", p, read p)) (corpus ()) in
     let generated group i src =
       let path = Filename.concat dir (Printf.sprintf "in/%s_%04d.march" group i) in
       write path src;
       (group, path, src)
     in
     let small = List.filter (fun (_, _, src) -> String.length src <= 4096) files |> Array.of_list in
     let rng = Random.State.make [| 20261225 |] in
     let damaged =
       List.init damaged_count (fun i ->
           let _, _, src = small.(Random.State.int rng (Array.length small)) in
           generated "damaged" i (damage rng src))
     in
     files @ [ generated "keywords" 0 (keywords_source ()) ] @ List.mapi (generated "hard") hard_cases
     @ List.mapi (generated "filter") filter_cases
     @ List.mapi (fun i body -> generated "parser" i ("mod T do\n" ^ body ^ "\nend")) parser_cases
     @ List.mapi (generated "errors") error_cases
     @ List.mapi (generated "deep") deep_cases
     @ List.mapi (generated "fmt") format_cases
     @ damaged)

(* The compiled dump program. *)
let lexdump =
  lazy
    (let dir = Lazy.force scratch in
     let source = Filename.concat (resolve "MARCH_TEST_SELFHOST_DIR") "lexdump.march" in
     let status =
       sh dir "%s --compile -o lexdump %s > compile.txt 2>&1" (Filename.quote (resolve "MARCH_TEST_BIN")) (Filename.quote source)
     in
     if status <> 0 then Alcotest.failf "%s did not compile:\n%s" source (read (Filename.concat dir "compile.txt"));
     write (Filename.concat dir "list.txt") (String.concat "\n" (List.map (fun (_, p, _) -> p) (Lazy.force inputs)) ^ "\n"))

(* The March transcript of one mode (`lex` or `filter`), split at its
   `== PATH` lines. *)
let march_sections mode =
  lazy
    (let dir = Lazy.force scratch in
     Lazy.force lexdump;
     if sh dir "./lexdump %s list.txt > %s.out.txt 2> %s.err.txt" mode mode mode <> 0 then
       Alcotest.failf "lexdump %s failed:\n%s" mode (read (Filename.concat dir (mode ^ ".err.txt")));
     let table = Hashtbl.create 4096 in
     let current = ref None in
     let flush () = match !current with Some (p, b) -> Hashtbl.replace table p (Buffer.contents b) | None -> () in
     String.split_on_char '\n' (read (Filename.concat dir (mode ^ ".out.txt")))
     |> List.iter (fun line ->
            if String.length line > 3 && String.sub line 0 3 = "== " then begin
              flush ();
              let b = Buffer.create 1024 in
              Buffer.add_string b (line ^ "\n");
              current := Some (String.sub line 3 (String.length line - 3), b)
            end
            else match !current with Some (_, b) when line <> "" -> Buffer.add_string b (line ^ "\n") | _ -> ());
     flush ();
     table)

let lex_sections = march_sections "lex"
let filter_sections = march_sections "filter"

(* The first line where two transcripts differ. *)
let first_difference expected actual =
  let rec go i = function
    | e :: es, a :: as_ -> if e = a then go (i + 1) (es, as_) else Printf.sprintf "line %d\n  OCaml: %s\n  March: %s" i e a
    | e :: _, [] -> Printf.sprintf "line %d\n  OCaml: %s\n  March: (nothing)" i e
    | [], a :: _ -> Printf.sprintf "line %d\n  OCaml: (nothing)\n  March: %s" i a
    | [], [] -> "no difference"
  in
  go 1 (String.split_on_char '\n' expected, String.split_on_char '\n' actual)

let check_group ~filtered group () =
  let table = Lazy.force (if filtered then filter_sections else lex_sections) in
  let mine = List.filter (fun (g, _, _) -> g = group) (Lazy.force inputs) in
  if mine = [] then Alcotest.failf "no input in group %s" group;
  Printf.printf "%d %s inputs\n" (List.length mine) group;
  let bad =
    List.filter_map
      (fun (_, path, src) ->
        let expected = ocaml_dump ~filtered path src in
        match Hashtbl.find_opt table path with
        | None -> Some (Printf.sprintf "%s: the March program printed nothing for it" path)
        | Some actual when actual <> expected -> Some (Printf.sprintf "%s: %s" path (first_difference expected actual))
        | Some _ -> None)
      mine
  in
  match bad with
  | [] -> ()
  | first :: _ ->
    failed := true;
    let dir = Lazy.force scratch in
    Alcotest.failf "%d of %d %s inputs %s differently (inputs kept in %s). The first:\n%s" (List.length bad)
      (List.length mine) group (if filtered then "filter" else "lex") dir first

(* ── MarchAst: the types, and show_ty ─────────────────────────────────── *)

module A = March_ast.Ast

(* Generated surface types.  They reach every constructor of [ty], both
   linearities that print, capture sets of every size, and the refinement
   shapes [show_ty] tells apart: the abstract shorthand `T[p]`, a definer's
   codomain, a definer's domain (binder `$x…` over `true`), and a plain one. *)
let ast_rng = Random.State.make [| 20261226 |]
let pick n = Random.State.int ast_rng n
let nm txt : A.name = { txt; span = A.dummy_span }
let one_of xs = List.nth xs (pick (List.length xs))
let var () = one_of [ "a"; "b"; "n"; "_"; "$x0"; "$x12"; "x'" ]
let con () = one_of [ "Int"; "String"; "List"; "Map"; "File.Handle"; "Bool" ]

let pred () : A.expr =
  let sp = A.dummy_span in
  match pick 5 with
  | 0 -> ELit (LitBool true, sp)
  | 1 -> ELit (LitBool false, sp)
  | 2 -> EApp (EVar (nm "p"), [ EVar (nm (var ())) ], sp)
  | 3 -> EApp (EVar (nm (one_of [ "=="; "<" ])), [ EVar (nm (var ())); EApp (EVar (nm "q"), [ EVar (nm "x") ], sp) ], sp)
  | _ -> EApp (EVar (nm "p"), [ EVar (nm "_"); EVar (nm "y") ], sp)

let needs_elem () : A.needs_elem =
  if pick 2 = 0 then NeedsVar (nm (var ()))
  else
    NeedsScope
      (List.init (1 + pick 2) (fun _ -> nm (one_of [ "IO"; "FileRead"; "Console" ])), one_of [ None; Some "\"/srv/\"" ])

let rec gen_ty depth : A.ty =
  let sub () = gen_ty (depth - 1) in
  let subs () = List.init (pick 4) (fun _ -> sub ()) in
  if depth = 0 then if pick 2 = 0 then TyCon (nm (con ()), []) else TyVar (nm (var ()))
  else
    match pick 13 with
    | 0 -> TyCon (nm (con ()), subs ())
    | 1 -> TyVar (nm (var ()))
    | 2 | 3 -> TyArrow (sub (), sub ())
    | 4 -> TyTuple (subs ())
    | 5 -> TyRecord (List.map (fun t -> (nm (var ()), t)) (subs ()))
    | 6 -> TyLinear (one_of [ A.Unrestricted; Linear; Affine; Ghost ], sub ())
    | 7 -> TyScoped (sub ())
    | 8 -> TyNeeds (sub (), List.init (pick 4) (fun _ -> needs_elem ()))
    | 9 -> TyNat (pick 100)
    | 10 -> TyNatOp (one_of [ A.NatAdd; NatMul ], sub (), sub ())
    | 11 -> TyChan (nm "Client", nm "Proto")
    | _ -> (
      let sp = A.dummy_span in
      (* Half the refinements are the shapes [show_ty] prints specially; a
         random binder and predicate almost never land on one. *)
      match pick 6 with
      | 0 -> TyRefine (sub (), Some (nm "_"), EApp (EVar (nm "p"), [ EVar (nm "_") ], sp))
      | 1 ->
        TyRefine (sub (), Some (nm "_"), EApp (EVar (nm "=="), [ EVar (nm "_"); EApp (EVar (nm "q"), [ EVar (nm "x") ], sp) ], sp))
      | 2 -> TyArrow (TyRefine (sub (), Some (nm (one_of [ "$x0"; "$x12"; "$"; "x" ])), ELit (LitBool true, sp)), sub ())
      | _ -> TyRefine (sub (), one_of [ None; Some (nm (var ())) ], pred ()))

(* A value of the OCaml type as a March expression that builds the value of
   the March type.  Every match here is exhaustive, so a new AST constructor
   is a compile error in this file until it is printed too. *)
let m_str s =
  let b = Buffer.create 16 in
  String.iter
    (function
      | ('"' | '\\' | '$') as c -> Printf.bprintf b "\\%c" c
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c -> Buffer.add_char b c)
    s;
  "\"" ^ Buffer.contents b ^ "\""

let m_list f xs = List.fold_right (fun x acc -> Printf.sprintf "Cons(%s, %s)" (f x) acc) xs "Nil"
let m_opt f = function None -> "None" | Some x -> Printf.sprintf "Some(%s)" (f x)
let m_pair f g (a, b) = Printf.sprintf "(%s, %s)" (f a) (g b)
let m_bool = string_of_bool
let m_int n = if n < 0 then Printf.sprintf "(0 - %d)" (-n) else string_of_int n

(* Both generated programs define sp (the dummy span), sx and nm. *)
let m_span (s : A.span) =
  if s = A.dummy_span then "sp()"
  else Printf.sprintf "sx(%s, %s, %s, %s, %s)" (m_str s.file) (m_int s.start_line) (m_int s.start_col) (m_int s.end_line) (m_int s.end_col)

let m_name (n : A.name) =
  if n.span = A.dummy_span then Printf.sprintf "nm(%s)" (m_str n.txt)
  else Printf.sprintf "{ txt: %s, span: %s }" (m_str n.txt) (m_span n.span)

let m_names = m_list m_name

let m_lin : A.linearity -> string = function
  | Unrestricted -> "LinUnrestricted" | Linear -> "LinLinear" | Affine -> "LinAffine" | Ghost -> "LinGhost"

let m_vis : A.visibility -> string = function Private -> "Private" | Public -> "Public"

(* A float goes through text: %.17g names one double, and strtod reads it back. *)
let m_lit : A.literal -> string = function
  | LitInt n -> Printf.sprintf "AstLitInt(%s)" (m_int n)
  | LitFloat f -> Printf.sprintf "AstLitFloat(fl(\"%.17g\"))" f
  | LitString s -> Printf.sprintf "AstLitString(%s)" (m_str s)
  | LitBool b -> Printf.sprintf "AstLitBool(%b)" b
  | LitAtom a -> Printf.sprintf "AstLitAtom(%s)" (m_str a)

let rec m_pat : A.pattern -> string = function
  | PatWild s -> Printf.sprintf "PatWild(%s)" (m_span s)
  | PatVar n -> Printf.sprintf "PatVar(%s)" (m_name n)
  | PatCon (n, ps) -> Printf.sprintf "PatCon(%s, %s)" (m_name n) (m_list m_pat ps)
  | PatAtom (a, ps, s) -> Printf.sprintf "PatAtom(%s, %s, %s)" (m_str a) (m_list m_pat ps) (m_span s)
  | PatTuple (ps, s) -> Printf.sprintf "PatTuple(%s, %s)" (m_list m_pat ps) (m_span s)
  | PatLit (l, s) -> Printf.sprintf "PatLit(%s, %s)" (m_lit l) (m_span s)
  | PatRecord (fs, s) -> Printf.sprintf "PatRecord(%s, %s)" (m_list (m_pair m_name m_pat) fs) (m_span s)
  | PatAs (p, n, s) -> Printf.sprintf "PatAs(%s, %s, %s)" (m_pat p) (m_name n) (m_span s)
  | PatOr (ps, s) -> Printf.sprintf "PatOr(%s, %s)" (m_list m_pat ps) (m_span s)

let m_needs : A.needs_elem -> string = function
  | NeedsVar n -> Printf.sprintf "NeedsVar(%s)" (m_name n)
  | NeedsScope (path, scope) -> Printf.sprintf "NeedsScope(%s, %s)" (m_names path) (m_opt m_str scope)

let m_scoped_paths = m_list (m_pair m_names (m_opt m_str))

let rec m_expr : A.expr -> string =
  let p = Printf.sprintf in
  function
  | ELit (l, s) -> p "ELit(%s, %s)" (m_lit l) (m_span s)
  | EVar n -> p "EVar(%s)" (m_name n)
  | EApp (f, args, s) -> p "EApp(%s, %s, %s)" (m_expr f) (m_exprs args) (m_span s)
  | ECon (n, args, s) -> p "ECon(%s, %s, %s)" (m_name n) (m_exprs args) (m_span s)
  | ELam (ps, body, s) -> p "ELam(%s, %s, %s)" (m_list m_param ps) (m_expr body) (m_span s)
  | EBlock (es, s) -> p "EBlock(%s, %s)" (m_exprs es) (m_span s)
  | ELet (b, s) -> p "ELet(%s, %s)" (m_binding b) (m_span s)
  | EMatch (e, bs, s) -> p "EMatch(%s, %s, %s)" (m_expr e) (m_list m_branch bs) (m_span s)
  | ETuple (es, s) -> p "ETuple(%s, %s)" (m_exprs es) (m_span s)
  | ERecord (fs, s) -> p "ERecord(%s, %s)" (m_list (m_pair m_name m_expr) fs) (m_span s)
  | ERecordUpdate (e, fs, s) -> p "ERecordUpdate(%s, %s, %s)" (m_expr e) (m_list (m_pair m_name m_expr) fs) (m_span s)
  | EField (e, n, s) -> p "EField(%s, %s, %s)" (m_expr e) (m_name n) (m_span s)
  | EIf (a, b, c, s) -> p "EIf(%s, %s, %s, %s)" (m_expr a) (m_expr b) (m_expr c) (m_span s)
  | ERestrict (es, body, s) -> p "ERestrict(%s, %s, %s)" (m_exprs es) (m_expr body) (m_span s)
  | EMock (es, h, body, s) -> p "EMock(%s, %s, %s, %s)" (m_exprs es) (m_expr h) (m_expr body) (m_span s)
  | ECond (arms, s) -> p "ECond(%s, %s)" (m_list (m_pair m_expr m_expr) arms) (m_span s)
  | EPipe (a, b, s) -> p "EPipe(%s, %s, %s)" (m_expr a) (m_expr b) (m_span s)
  | EAnnot (e, t, s) -> p "EAnnot(%s, %s, %s)" (m_expr e) (m_ty t) (m_span s)
  | EHole (n, s) -> p "EHole(%s, %s)" (m_opt m_name n) (m_span s)
  | EAtom (a, es, s) -> p "EAtom(%s, %s, %s)" (m_str a) (m_exprs es) (m_span s)
  | ESend (a, b, s) -> p "ESend(%s, %s, %s)" (m_expr a) (m_expr b) (m_span s)
  | ESpawn (e, s) -> p "ESpawn(%s, %s)" (m_expr e) (m_span s)
  | EResultRef i -> p "EResultRef(%s)" (m_opt m_int i)
  | EDbg (e, s) -> p "EDbg(%s, %s)" (m_opt m_expr e) (m_span s)
  | ELetFn (n, ps, ret, body, s) ->
    p "ELetFn(%s, %s, %s, %s, %s)" (m_name n) (m_list m_param ps) (m_opt m_ty ret) (m_expr body) (m_span s)
  | ELetQ (pat, v, k, s) -> p "ELetQ(%s, %s, %s, %s)" (m_pat pat) (m_expr v) (m_expr k) (m_span s)
  | ELetStar (pat, v, k, s) -> p "ELetStar(%s, %s, %s, %s)" (m_pat pat) (m_expr v) (m_expr k) (m_span s)
  | EAssert (e, s) -> p "EAssert(%s, %s)" (m_expr e) (m_span s)
  | ESigil (n, e, s) -> p "ESigil(%s, %s, %s)" (m_str n) (m_expr e) (m_span s)
  | EProof (pr, s) -> p "EProof(%s, %s)" (m_proof pr) (m_span s)
  | ERefineMsg (e, msg, s) -> p "ERefineMsg(%s, %s, %s)" (m_expr e) (m_str msg) (m_span s)

and m_exprs es = m_list m_expr es

and m_proof : A.proof -> string = function
  | PAssertBy (e, hints) -> Printf.sprintf "PAssertBy(%s, %s)" (m_expr e) (m_exprs hints)
  | PExistsBy (a, b) -> Printf.sprintf "PExistsBy(%s, %s)" (m_expr a) (m_expr b)
  | PReveal e -> Printf.sprintf "PReveal(%s)" (m_expr e)
  | PWithFuel (e, n, body) -> Printf.sprintf "PWithFuel(%s, %s, %s)" (m_expr e) (m_int n) (m_exprs body)
  | PCalc (e, steps) ->
    Printf.sprintf "PCalc(%s, %s)" (m_expr e)
      (m_list
         (fun (c : A.calc_step) ->
           Printf.sprintf "{ cs_op: %s, cs_rhs: %s, cs_hint: %s, cs_span: %s }" (m_str c.cs_op) (m_expr c.cs_rhs)
             (m_exprs c.cs_hint) (m_span c.cs_span))
         steps)

and m_param (x : A.param) =
  Printf.sprintf "{ param_name: %s, param_ty: %s, param_lin: %s }" (m_name x.param_name) (m_opt m_ty x.param_ty) (m_lin x.param_lin)

and m_binding (b : A.binding) =
  Printf.sprintf "{ bind_pat: %s, bind_ty: %s, bind_lin: %s, bind_expr: %s }" (m_pat b.bind_pat) (m_opt m_ty b.bind_ty)
    (m_lin b.bind_lin) (m_expr b.bind_expr)

and m_branch (b : A.branch) =
  Printf.sprintf "{ branch_pat: %s, branch_guard: %s, branch_body: %s }" (m_pat b.branch_pat) (m_opt m_expr b.branch_guard)
    (m_expr b.branch_body)

and m_ty : A.ty -> string = function
  | TyCon (n, args) -> Printf.sprintf "TyCon(%s, %s)" (m_name n) (m_list m_ty args)
  | TyVar n -> Printf.sprintf "TyVar(%s)" (m_name n)
  | TyArrow (a, b) -> Printf.sprintf "TyArrow(%s, %s)" (m_ty a) (m_ty b)
  | TyTuple ts -> Printf.sprintf "TyTuple(%s)" (m_list m_ty ts)
  | TyRecord fs -> Printf.sprintf "TyRecord(%s)" (m_list (m_pair m_name m_ty) fs)
  | TyLinear (l, t) -> Printf.sprintf "TyLinear(%s, %s)" (m_lin l) (m_ty t)
  | TyScoped t -> Printf.sprintf "TyScoped(%s)" (m_ty t)
  | TyNeeds (t, es) -> Printf.sprintf "TyNeeds(%s, %s)" (m_ty t) (m_list m_needs es)
  | TyNat n -> Printf.sprintf "TyNat(%s)" (m_int n)
  | TyNatOp (op, a, b) -> Printf.sprintf "TyNatOp(%s, %s, %s)" (match op with NatAdd -> "NatAdd" | NatMul -> "NatMul") (m_ty a) (m_ty b)
  | TyChan (r, pr) -> Printf.sprintf "TyChan(%s, %s)" (m_name r) (m_name pr)
  | TyRefine (t, binder, e) -> Printf.sprintf "TyRefine(%s, %s, %s)" (m_ty t) (m_opt m_name binder) (m_expr e)

let m_named_tys = m_list (m_pair m_name m_ty)

let m_fn_param : A.fn_param -> string = function
  | FPPat pat -> Printf.sprintf "FPPat(%s)" (m_pat pat)
  | FPNamed x -> Printf.sprintf "FPNamed(%s)" (m_param x)
  | FPDefault (x, e) -> Printf.sprintf "FPDefault(%s, %s)" (m_param x) (m_expr e)

let m_fn_def (fd : A.fn_def) =
  let clause (c : A.fn_clause) =
    Printf.sprintf "{ fc_params: %s, fc_guard: %s, fc_body: %s, fc_span: %s, fc_params_span: %s }" (m_list m_fn_param c.fc_params)
      (m_opt m_expr c.fc_guard) (m_expr c.fc_body) (m_span c.fc_span) (m_span c.fc_params_span)
  in
  Printf.sprintf
    "{ fn_name: %s, fn_vis: %s, fn_doc: %s, fn_attrs: %s, fn_ret_ty: %s, fn_clauses: %s, fn_bounds: %s, fn_attr_args: %s, fn_needs: %s }"
    (m_name fd.fn_name) (m_vis fd.fn_vis) (m_opt m_str fd.fn_doc) (m_list m_str fd.fn_attrs) (m_opt m_ty fd.fn_ret_ty)
    (m_list clause fd.fn_clauses) (m_named_tys fd.fn_bounds)
    (m_list (m_pair m_str m_exprs) fd.fn_attr_args)
    (m_opt (m_pair m_scoped_paths m_span) fd.fn_needs)

let m_field (f : A.field) =
  Printf.sprintf "{ fld_name: %s, fld_ty: %s, fld_lin: %s }" (m_name f.fld_name) (m_ty f.fld_ty) (m_lin f.fld_lin)

let m_type_def : A.type_def -> string = function
  | TDAlias (t, values) -> Printf.sprintf "TDAlias(%s, %s)" (m_ty t) (m_named_tys values)
  | TDVariant vs ->
    Printf.sprintf "TDVariant(%s)"
      (m_list
         (fun (v : A.variant) ->
           Printf.sprintf "{ var_name: %s, var_args: %s, var_vis: %s }" (m_name v.var_name) (m_list m_ty v.var_args) (m_vis v.var_vis))
         vs)
  | TDRecord fs -> Printf.sprintf "TDRecord(%s)" (m_list m_field fs)

let m_handler (h : A.actor_handler) =
  Printf.sprintf "{ ah_msg: %s, ah_params: %s, ah_ensures: %s, ah_body: %s }" (m_name h.ah_msg) (m_list m_param h.ah_params)
    (m_opt m_expr h.ah_ensures) (m_expr h.ah_body)

let m_supervise (sc : A.supervise_config) =
  let field (f : A.supervise_field) =
    Printf.sprintf "{ sf_name: %s, sf_ty: %s, sf_init_args: %s, sf_restart: %s, sf_shutdown: %s }" (m_name f.sf_name) (m_ty f.sf_ty)
      (m_exprs f.sf_init_args)
      (match f.sf_restart with Permanent -> "RestartPermanent" | Transient -> "RestartTransient" | Temporary -> "RestartTemporary")
      (match f.sf_shutdown with
       | ShutdownBrutal -> "ShutdownBrutal"
       | ShutdownMs n -> Printf.sprintf "ShutdownMs(%s)" (m_int n)
       | ShutdownInfinity -> "ShutdownInfinity")
  in
  Printf.sprintf
    "{ sc_fields: %s, sc_strategy: %s, sc_max_restarts: %s, sc_window_secs: %s, sc_order: %s, sc_backoff: { bo_base_ms: %s, bo_cap_ms: %s, bo_jitter_pct: %s } }"
    (m_list field sc.sc_fields)
    (match sc.sc_strategy with OneForOne -> "StratOneForOne" | OneForAll -> "StratOneForAll" | RestForOne -> "StratRestForOne")
    (m_int sc.sc_max_restarts) (m_int sc.sc_window_secs) (m_names sc.sc_order) (m_int sc.sc_backoff.bo_base_ms)
    (m_int sc.sc_backoff.bo_cap_ms) (m_int sc.sc_backoff.bo_jitter_pct)

let m_actor (a : A.actor_def) =
  Printf.sprintf
    "{ actor_state: %s, actor_init_params: %s, actor_init: %s, actor_handlers: %s, actor_supervise: %s, actor_compat: %s, actor_invariant: %s, actor_mailbox: %s, actor_remote: %s, actor_on_stop: %s, actor_migrate: %s, actor_internal: %s }"
    (m_list m_field a.actor_state) (m_list m_param a.actor_init_params) (m_expr a.actor_init) (m_list m_handler a.actor_handlers)
    (m_opt m_supervise a.actor_supervise) (m_str a.actor_compat) (m_opt m_expr a.actor_invariant)
    (m_opt (m_pair m_int m_int) a.actor_mailbox) (m_bool a.actor_remote) (m_opt m_handler a.actor_on_stop)
    (m_opt (m_pair m_name m_expr) a.actor_migrate) (m_bool a.actor_internal)

let rec m_step : A.protocol_step -> string = function
  | ProtoMsg (a, b, t, label) -> Printf.sprintf "ProtoMsg(%s, %s, %s, %s)" (m_name a) (m_name b) (m_ty t) (m_opt m_name label)
  | ProtoLoop (steps, atomic) -> Printf.sprintf "ProtoLoop(%s, %b)" (m_list m_step steps) atomic
  | ProtoChoice (r, branches) -> Printf.sprintf "ProtoChoice(%s, %s)" (m_name r) (m_list (m_pair m_name (m_list m_step)) branches)
  | ProtoStop s -> Printf.sprintf "ProtoStop(%s)" (m_span s)
  | ProtoMayCrash (rs, s) -> Printf.sprintf "ProtoMayCrash(%s, %s)" (m_names rs) (m_span s)
  | ProtoCrashOr (step, crash, s) -> Printf.sprintf "ProtoCrashOr(%s, %s, %s)" (m_step step) (m_list m_step crash) (m_span s)
  | ProtoRoleNeeds (r, caps, s) -> Printf.sprintf "ProtoRoleNeeds(%s, %s, %s)" (m_name r) (m_names caps) (m_span s)

let m_applied = m_list (m_pair m_name (m_list m_ty))

let m_interface (i : A.interface_def) =
  Printf.sprintf
    "{ iface_name: %s, iface_param: %s, iface_superclasses: %s, iface_assoc_types: %s, iface_methods: %s, iface_laws: %s }"
    (m_name i.iface_name) (m_name i.iface_param) (m_applied i.iface_superclasses)
    (m_list
       (fun (a : A.assoc_type_decl) -> Printf.sprintf "{ at_name: %s, at_constraints: %s }" (m_name a.at_name) (m_list m_ty a.at_constraints))
       i.iface_assoc_types)
    (m_list
       (fun (m : A.method_decl) ->
         Printf.sprintf "{ md_name: %s, md_ty: %s, md_default: %s, md_needs: %s }" (m_name m.md_name) (m_ty m.md_ty)
           (m_opt m_expr m.md_default)
           (m_opt (m_pair (m_list m_names) m_span) m.md_needs))
       i.iface_methods)
    (m_list m_fn_def i.iface_laws)

(* Every declaration is its own function of the generated program, so no
   function is huge: [emit] takes a declaration's expression and gives the
   call that stands for it. *)
let rec m_decl emit (d : A.decl) : string =
  let p = Printf.sprintf in
  let decls ds = m_list (fun d -> emit (m_decl emit d)) ds in
  match d with
  | DFn (fd, s) -> p "DFn(%s, %s)" (m_fn_def fd) (m_span s)
  | DLet (v, b, s) -> p "DLet(%s, %s, %s)" (m_vis v) (m_binding b) (m_span s)
  | DType (v, n, ps, def, s) -> p "DType(%s, %s, %s, %s, %s)" (m_vis v) (m_name n) (m_names ps) (m_type_def def) (m_span s)
  | DActor (v, n, a, s) -> p "DActor(%s, %s, %s, %s)" (m_vis v) (m_name n) (m_actor a) (m_span s)
  | DProtocol (n, pd, s) ->
    p "DProtocol(%s, { proto_steps: %s, proto_attrs: %s }, %s)" (m_name n) (m_list m_step pd.proto_steps) (m_list m_str pd.proto_attrs)
      (m_span s)
  | DMod (n, v, ds, s) -> p "DMod(%s, %s, %s, %s)" (m_name n) (m_vis v) (decls ds) (m_span s)
  | DSig (n, sd, s) ->
    p "DSig(%s, { sig_types: %s, sig_fns: %s }, %s)" (m_name n) (m_list (m_pair m_name m_names) sd.sig_types) (m_named_tys sd.sig_fns)
      (m_span s)
  | DInterface (i, s) -> p "DInterface(%s, %s)" (m_interface i) (m_span s)
  | DImpl (i, s) ->
    p "DImpl({ impl_iface: %s, impl_ty: %s, impl_constraints: %s, impl_assoc_types: %s, impl_methods: %s }, %s)" (m_name i.impl_iface)
      (m_ty i.impl_ty) (m_applied i.impl_constraints) (m_named_tys i.impl_assoc_types)
      (m_list (m_pair m_name m_fn_def) i.impl_methods)
      (m_span s)
  | DExtern (e, s) ->
    let fn (f : A.extern_fn) =
      p "{ ef_name: %s, ef_params: %s, ef_param_consumed: %s, ef_blocking: %b, ef_raises: %b, ef_ret_ty: %s, ef_symbol: %s }"
        (m_name f.ef_name) (m_named_tys f.ef_params) (m_list m_bool f.ef_param_consumed) f.ef_blocking f.ef_raises (m_ty f.ef_ret_ty)
        (m_opt m_str f.ef_symbol)
    in
    p "DExtern({ ext_lib_name: %s, ext_cap_ty: %s, ext_fns: %s }, %s)" (m_str e.ext_lib_name) (m_ty e.ext_cap_ty) (m_list fn e.ext_fns)
      (m_span s)
  | DUse (u, s) ->
    p "DUse({ use_path: %s, use_sel: %s }, %s)" (m_names u.use_path)
      (match u.use_sel with
       | UseAll -> "UseAll"
       | UseNames ns -> p "UseNames(%s)" (m_names ns)
       | UseSingle -> "UseSingle"
       | UseExcept ns -> p "UseExcept(%s)" (m_names ns))
      (m_span s)
  | DAlias (a, s) -> p "DAlias({ alias_path: %s, alias_name: %s }, %s)" (m_names a.alias_path) (m_name a.alias_name) (m_span s)
  | DNeeds (paths, s) -> p "DNeeds(%s, %s)" (m_scoped_paths paths) (m_span s)
  | DProofCap (n, dict, s) -> p "DProofCap(%s, %s, %s)" (m_name n) (m_opt m_name dict) (m_span s)
  | DOpts (opts, s) -> p "DOpts(%s, %s)" (m_list m_str opts) (m_span s)
  | DAlwaysLinearType (l, v, n, ps, def, s) ->
    p "DAlwaysLinearType(%s, %s, %s, %s, %s, %s)" (m_lin l) (m_vis v) (m_name n) (m_names ps) (m_type_def def) (m_span s)
  | DTransitions (n, ts, s) ->
    p "DTransitions(%s, %s, %s)" (m_name n)
      (m_list
         (fun (t : A.transition) ->
           p "{ tr_resource: %s, tr_from: %s, tr_to: %s, tr_via: %s, tr_span: %s }" (m_name t.tr_resource) (m_name t.tr_from)
             (m_name t.tr_to) (m_name t.tr_via) (m_span t.tr_span))
         ts)
      (m_span s)
  | DApp (a, s) ->
    p "DApp({ app_name: %s, app_body: %s, app_on_start: %s, app_on_stop: %s }, %s)" (m_name a.app_name) (m_expr a.app_body)
      (m_opt m_expr a.app_on_start) (m_opt m_expr a.app_on_stop) (m_span s)
  | DDeriving (n, ifaces, s) -> p "DDeriving(%s, %s, %s)" (m_name n) (m_names ifaces) (m_span s)
  | DSatisfy (ifaces, tys, s) -> p "DSatisfy(%s, %s, %s)" (m_names ifaces) (m_names tys) (m_span s)
  | DTest (t, s) -> p "DTest({ test_name: %s, test_body: %s }, %s)" (m_str t.test_name) (m_expr t.test_body) (m_span s)
  | DDescribe (text, ds, s) -> p "DDescribe(%s, %s, %s)" (m_str text) (decls ds) (m_span s)
  | DSetup (e, s) -> p "DSetup(%s, %s)" (m_expr e) (m_span s)
  | DSetupAll (e, s) -> p "DSetupAll(%s, %s)" (m_expr e) (m_span s)

let ast_types = lazy (List.init 240 (fun i -> gen_ty (1 + (i mod 4))))

(* One function for every 20 types, so no function of the program is huge. *)
let ast_program types =
  let b = Buffer.create 65536 in
  Buffer.add_string b
    "mod AstPort do\n  needs IO.Console\n\n  pfn sp() : AstSpan do MarchAst.dummy_span() end\n  pfn nm(s : String) : AstName do MarchAst.bare(s) end\n\n  pfn show(t : AstTy) : Unit do\n    println(MarchAst.show_ty(t))\n    println(bool_to_string(MarchAst.inspect_unprintable_ty(t)))\n    ()\n  end\n";
  let chunks = (List.length types + 19) / 20 in
  for c = 0 to chunks - 1 do
    Printf.bprintf b "\n  pfn part%d() : Unit do\n" c;
    List.iteri (fun i t -> if i / 20 = c then Printf.bprintf b "    show(%s)\n" (m_ty t)) types;
    Buffer.add_string b "  end\n"
  done;
  Buffer.add_string b "\n  fn main() : Unit do\n";
  for c = 0 to chunks - 1 do
    Printf.bprintf b "    part%d()\n" c
  done;
  Buffer.add_string b "  end\nend\n";
  Buffer.contents b

let test_ast () =
  let dir = Lazy.force scratch in
  let types = Lazy.force ast_types in
  let expected = List.concat_map (fun t -> [ A.show_ty t; string_of_bool (A.inspect_unprintable_ty t) ]) types in
  write (Filename.concat dir "ast_port.march") (ast_program types);
  if sh dir "%s --compile -o ast_port ast_port.march > ast_compile.txt 2>&1" (Filename.quote (resolve "MARCH_TEST_BIN")) <> 0 then begin
    failed := true;
    Alcotest.failf "the generated program did not compile (kept in %s):\n%s" dir (read (Filename.concat dir "ast_compile.txt"))
  end;
  if sh dir "./ast_port > ast_out.txt 2> ast_err.txt" <> 0 then begin
    failed := true;
    Alcotest.failf "the generated program failed:\n%s" (read (Filename.concat dir "ast_err.txt"))
  end;
  let actual = String.split_on_char '\n' (String.trim (read (Filename.concat dir "ast_out.txt"))) in
  if List.length actual <> List.length expected then begin
    failed := true;
    Alcotest.failf "%d lines from OCaml, %d from March (kept in %s)" (List.length expected) (List.length actual) dir
  end;
  List.iteri
    (fun i (e, a) ->
      if e <> a then begin
        failed := true;
        Alcotest.failf "type %d (kept in %s)\n  March value: %s\n  OCaml: %s\n  March: %s" (i / 2) dir (m_ty (List.nth types (i / 2))) e a
      end)
    (List.combine expected actual)

(* ── MarchAstJson: the AST as JSON ────────────────────────────────────── *)

module J = March_dump.Ast_json

let ocaml_json (m : A.module_) = J.module_to_json ~types:(Hashtbl.create 1) m

(* What a dump exercises: every `"key":` in it, and every `"kind":"Name"`. *)
let features json =
  let found = Hashtbl.create 64 in
  let n = String.length json in
  let rec word i = if i < n && (match json.[i] with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) then word (i + 1) else i in
  let i = ref 0 in
  while !i < n do
    (if json.[!i] = '"' then begin
       let j = word (!i + 1) in
       if j > !i + 1 && j + 1 < n && json.[j] = '"' && json.[j + 1] = ':' then begin
         let key = String.sub json (!i + 1) (j - !i - 1) in
         Hashtbl.replace found key ();
         if key = "kind" && j + 2 < n && json.[j + 2] = '"' then begin
           let k = word (j + 3) in
           Hashtbl.replace found ("kind=" ^ String.sub json (j + 3) (k - j - 3)) ()
         end
       end
     end);
    incr i
  done;
  Hashtbl.fold (fun k () acc -> k :: acc) found []

(* Trees the parser does not make (the desugarer and the REPL do), and
   values the corpus is thin on: floats of every layout, strings with
   control bytes, negative numbers. *)
let synthetic : A.module_ =
  let sp : A.span = { file = "syn\"thetic\\.march"; start_line = 3; start_col = 0; end_line = 4; end_col = 17 } in
  let n txt : A.name = { txt; span = sp } in
  let lit l = A.ELit (l, sp) in
  let floats =
    [ 0.0; 1.0; 1.5; 0.1; 100.0; 1e15; 1e16; 123456789012345678.0; 1e17; 1e22; 1e23; 1e-4; 1e-5; 0.000123; 5e-324; 2.2250738585072014e-308;
      1.7976931348623157e308; 9007199254740993.0; 0.3; 2.5e-7; 6.02e23; 1e100; 1e-100; 4.35; 0.5; 99999999999999999.0; -2.75; -1e-9;
      Float.nan; Float.infinity; Float.neg_infinity; 3.0e10; 1.0e-10; 123.456e5;
      (* exact ties at the eighteenth digit: printf rounds half to even *)
      1000000000000000.25; 1000000000000000.75; 2000000000000001.25; 1999999999999999.75 ]
  in
  let strings = [ ""; "plain"; "q\"uote"; "back\\slash"; "line\nbreak"; "tab\tcr\r"; "ctl\x01\x02\x1f\x7f"; "utf8 \xc3\xa9 \xe2\x82\xac"; "$dollar ${x}" ] in
  let body =
    A.EBlock
      ( List.map (fun f -> lit (A.LitFloat f)) floats
        @ List.map (fun s -> lit (A.LitString s)) strings
        @ [ lit (A.LitInt (-42)); lit (A.LitInt max_int); lit (A.LitInt 0); lit (A.LitAtom "ok"); lit (A.LitBool false);
            A.EResultRef None; A.EResultRef (Some 3); A.EResultRef (Some 0);
            A.ELetStar (A.PatVar (n "x"), A.EVar (n "xs"), A.EVar (n "x"), sp);
            A.ELetQ (A.PatWild sp, A.EVar (n "r"), A.EVar (n "k"), sp);
            A.EDbg (None, sp); A.EDbg (Some (A.EVar (n "v")), sp); A.EHole (None, sp); A.EHole (Some (n "h"), sp);
            A.ERefineMsg (A.EVar (n "p"), "must hold\n", sp);
            A.EProof (A.PExistsBy (A.EVar (n "a"), A.EVar (n "w")), sp);
            A.EProof (A.PWithFuel (A.EVar (n "f"), 3, [ A.EVar (n "b") ]), sp);
            A.EAnnot (A.EVar (n "v"), A.TyNat 7, sp);
            A.EAnnot (A.EVar (n "v"), A.TyNatOp (A.NatMul, A.TyNat 2, A.TyNatOp (A.NatAdd, A.TyVar (n "n"), A.TyNat 1)), sp);
            A.EAnnot (A.EVar (n "v"), A.TyNeeds (A.TyScoped (A.TyCon (n "H", [])), [ A.NeedsVar (n "c") ]), sp);
            A.EAnnot (A.EVar (n "v"), A.TyChan (n "Client", n "Proto"), sp);
            A.EAnnot (A.EVar (n "v"), A.TyLinear (A.Ghost, A.TyLinear (A.Affine, A.TyRecord [ (n "a", A.TyTuple []) ])), sp);
            A.EMock ([ A.EVar (n "e") ], A.EVar (n "h"), A.EVar (n "b"), sp);
            A.ERestrict ([], A.EVar (n "b"), sp) ],
        sp )
  in
  let fd : A.fn_def =
    { fn_name = n "synthetic"; fn_vis = A.Private; fn_doc = Some "doc\twith \"quotes\""; fn_attrs = [ "inline"; "lemma" ]; fn_ret_ty = None;
      fn_clauses = [ { fc_params = []; fc_guard = None; fc_body = body; fc_span = sp; fc_params_span = sp } ]; fn_bounds = [];
      fn_attr_args = [ ("deprecated", [ lit (A.LitString "x") ]) ]; fn_needs = Some ([ ([ n "IO"; n "Console" ], Some "s") ], sp) }
  in
  { mod_name = { txt = "Synthetic"; span = A.dummy_span };
    mod_decls =
      [ A.DFn (fd, sp); A.DProofCap (n "Total", Some (n "d"), sp); A.DOpts ([ "a"; "b\n" ], sp);
        A.DAlwaysLinearType (A.Affine, A.Public, n "T", [ n "a" ], A.TDAlias (A.TyVar (n "a"), [ (n "v", A.TyNat 1) ]), sp);
        A.DAlwaysLinearType (A.Linear, A.Private, n "U", [], A.TDRecord [], sp);
        A.DNeeds ([ ([ n "IO" ], None); ([ n "IO"; n "Mut" ], Some "cache") ], sp);
        A.DSetup (A.EVar (n "s"), sp); A.DSetupAll (A.EVar (n "s"), sp);
        A.DUse ({ use_path = [ n "List" ]; use_sel = A.UseExcept [ n "map" ] }, sp);
        A.DProtocol
          ( n "P",
            { proto_steps =
                [ A.ProtoLoop ([ A.ProtoStop sp ], true); A.ProtoLoop ([], false); A.ProtoMsg (n "A", n "B", A.TyTuple [], Some (n "tick"));
                  A.ProtoMayCrash ([ n "A" ], sp); A.ProtoRoleNeeds (n "A", [ n "IO" ], sp);
                  A.ProtoCrashOr (A.ProtoMsg (n "A", n "B", A.TyTuple [], None), [ A.ProtoStop sp ], sp);
                  A.ProtoChoice (n "A", [ (n "go", [ A.ProtoStop sp ]); (n "no", []) ]) ];
              proto_attrs = [ "endpoints" ] },
            sp ) ] }

(* The trees: [synthetic], then corpus files chosen greedily so that each
   adds a key or a node kind no earlier one had, then the first small files
   for volume.  A file over 8000 bytes is left out to keep the generated
   program small. *)
let json_modules =
  lazy
    (let parsed =
       List.filter_map
         (fun (group, path, src) ->
           if group <> "corpus" || String.length src > 8000 then None
           else
             match March_parser.Parse.module_ ~filename:path src with
             | Ok m -> Some (path, String.length src, m)
             | Error _ -> None
             | exception _ -> None)
         (Lazy.force inputs)
     in
     let seen = Hashtbl.create 256 in
     let adds m = List.exists (fun f -> not (Hashtbl.mem seen f)) (features (ocaml_json m)) in
     let note m = List.iter (fun f -> Hashtbl.replace seen f ()) (features (ocaml_json m)) in
     note synthetic;
     let small = ref 0 in
     let chosen =
       List.filter
         (fun (_, size, m) ->
           if adds m then (note m; true)
           else if size <= 1500 && !small < 30 then (incr small; true)
           else false)
         parsed
     in
     (("synthetic", synthetic) :: List.map (fun (path, _, m) -> (path, m)) chosen, Hashtbl.fold (fun k () acc -> k :: acc) seen []))

(* Every node kind the OCaml writer can print.  The test fails if the trees
   above miss one, so a kind cannot go untested without this list saying so. *)
let all_kinds =
  [ "Unrestricted"; "Linear"; "Affine"; "Ghost"; "Private"; "Public"; "LitInt"; "LitFloat"; "LitString"; "LitBool"; "LitAtom"; "PatWild";
    "PatVar"; "PatCon"; "PatAtom"; "PatTuple"; "PatLit"; "PatRecord"; "PatAs"; "PatOr"; "ELit"; "EVar"; "EApp"; "ECon"; "ELam"; "EBlock";
    "ELet"; "EMatch"; "ETuple"; "ERecord"; "ERecordUpdate"; "EField"; "EIf"; "ERestrict"; "EMock"; "ECond"; "EPipe"; "EAnnot"; "EHole";
    "EAtom"; "ESend"; "ESpawn"; "EResultRef"; "EDbg"; "ELetFn"; "ELetQ"; "ELetStar"; "EProof"; "EAssert"; "ESigil"; "ERefineMsg"; "TyCon";
    "TyVar"; "TyArrow"; "TyTuple"; "TyRecord"; "TyLinear"; "TyScoped"; "TyNat"; "TyNatOp"; "TyChan"; "TyRefine"; "NatAdd"; "NatMul"; "DFn";
    "DLet"; "DType"; "DActor"; "DProtocol"; "DMod"; "DSig"; "DInterface"; "DImpl"; "DExtern"; "DUse"; "DAlias"; "DNeeds"; "DProofCap";
    "DOpts"; "DAlwaysLinearType"; "DTransitions"; "DApp"; "DDeriving"; "DSatisfy"; "DTest"; "DDescribe"; "DSetup"; "DSetupAll"; "UseAll";
    "UseNames"; "UseSingle"; "UseExcept"; "FPPat"; "FPNamed"; "FPDefault"; "TDAlias"; "TDVariant"; "TDRecord"; "OneForOne"; "OneForAll";
    "RestForOne"; "ProtoMsg"; "ProtoLoop"; "ProtoStop"; "ProtoMayCrash"; "ProtoRoleNeeds"; "ProtoCrashOr"; "ProtoChoice" ]

let json_program modules =
  let b = Buffer.create (1 lsl 20) in
  Buffer.add_string b
    "mod AstJsonPort do\n  needs IO.Console\n\n  pfn sp() : AstSpan do MarchAst.dummy_span() end\n  pfn sx(f : String, a : Int, b : Int, c : Int, d : Int) : AstSpan do\n    { file: f, start_line: a, start_col: b, end_line: c, end_col: d }\n  end\n  pfn nm(s : String) : AstName do MarchAst.bare(s) end\n  pfn fl(s : String) : Float do\n    match string_to_float(s) do\n      Some(f) -> f\n      None -> 0.0\n    end\n  end\n";
  let count = ref 0 in
  let emit text =
    let k = !count in
    incr count;
    Printf.bprintf b "\n  pfn d%d() : AstDecl do\n    %s\n  end\n" k text;
    Printf.sprintf "d%d()" k
  in
  List.iteri
    (fun i (_, (m : A.module_)) ->
      let decls = m_list (fun d -> emit (m_decl emit d)) m.mod_decls in
      Printf.bprintf b "\n  pfn m%d() : AstModule do\n    { mod_name: %s, mod_decls: %s }\n  end\n" i (m_name m.mod_name) decls)
    modules;
  Buffer.add_string b "\n  fn main() : Unit do\n";
  List.iteri (fun i _ -> Printf.bprintf b "    println(MarchAstJson.module_(m%d()))\n" i) modules;
  Buffer.add_string b "    ()\n  end\nend\n";
  Buffer.contents b

let test_json () =
  let dir = Lazy.force scratch in
  let modules, seen = Lazy.force json_modules in
  let missing = List.filter (fun k -> not (List.mem ("kind=" ^ k) seen)) all_kinds in
  if missing <> [] then Alcotest.failf "no tree in the test has these node kinds: %s" (String.concat ", " missing);
  Printf.printf "%d trees, %d keys and kinds\n%!" (List.length modules) (List.length seen);
  write (Filename.concat dir "json_port.march") (json_program modules);
  if sh dir "%s --compile -o json_port json_port.march > json_compile.txt 2>&1" (Filename.quote (resolve "MARCH_TEST_BIN")) <> 0 then begin
    failed := true;
    Alcotest.failf "the generated program did not compile (kept in %s):\n%s" dir (read (Filename.concat dir "json_compile.txt"))
  end;
  if sh dir "./json_port > json_out.txt 2> json_err.txt" <> 0 then begin
    failed := true;
    Alcotest.failf "the generated program failed (kept in %s):\n%s" dir (read (Filename.concat dir "json_err.txt"))
  end;
  let actual = String.split_on_char '\n' (String.trim (read (Filename.concat dir "json_out.txt"))) in
  if List.length actual <> List.length modules then begin
    failed := true;
    Alcotest.failf "%d trees, %d lines from March (kept in %s)" (List.length modules) (List.length actual) dir
  end;
  List.iter2
    (fun (path, m) got ->
      let want = ocaml_json m in
      if want <> got then begin
        failed := true;
        let n = min (String.length want) (String.length got) in
        let rec first i = if i < n && want.[i] = got.[i] then first (i + 1) else i in
        let at = first 0 in
        let from = max 0 (at - 60) in
        let cut s = String.sub s from (min 140 (String.length s - from)) in
        Alcotest.failf "%s dumps differently, from byte %d (kept in %s)\n  OCaml: %s\n  March: %s" path at dir (cut want) (cut got)
      end)
    modules actual

(* ── MarchParser ───────────────────────────────────────────────────────── *)

(* Both parsers on the same file: the tree as one line of JSON, or `ERROR`
   for a rejected program.  Only the verdict of a rejected program is
   compared, not where or why: MarchParser does not port the text of parse
   errors, and a recursive-descent parser gives up at another token than an
   LR one does. *)
let parse_sections = march_sections "parse"

let ocaml_parse path src =
  match March_parser.Parse.module_ ~filename:path src with
  | Ok m -> Printf.sprintf "== %s\n%s\n" path (ocaml_json m)
  | Error _ -> Printf.sprintf "== %s\nERROR\n" path

let verdict_only section =
  match String.split_on_char '\n' section with
  | head :: second :: _ when String.length second >= 5 && String.sub second 0 5 = "ERROR" -> head ^ "\nERROR\n"
  | _ -> section

let check_parse group () =
  let table = Lazy.force parse_sections in
  let mine = List.filter (fun (g, _, _) -> g = group) (Lazy.force inputs) in
  if mine = [] then Alcotest.failf "no input in group %s" group;
  let accepted = ref 0 in
  let bad =
    List.filter_map
      (fun (_, path, src) ->
        let want = ocaml_parse path src in
        if not (String.ends_with ~suffix:"\nERROR\n" want) then incr accepted;
        match Hashtbl.find_opt table path with
        | None -> Some (Printf.sprintf "%s: the March program printed nothing for it" path)
        | Some got when verdict_only got <> want ->
          let got_err = verdict_only got <> got || String.ends_with ~suffix:"\nERROR\n" got in
          let want_err = String.ends_with ~suffix:"\nERROR\n" want in
          if got_err && not want_err then
            Some (Printf.sprintf "%s: OCaml accepts it, March rejects it: %s" path (String.trim (List.nth (String.split_on_char '\n' got) 1)))
          else if want_err then Some (Printf.sprintf "%s: OCaml rejects it, March accepts it" path)
          else begin
            let n = min (String.length want) (String.length got) in
            let rec first i = if i < n && want.[i] = got.[i] then first (i + 1) else i in
            let at = first 0 in
            let from = max 0 (at - 100) in
            let cut s = String.sub s from (min 220 (String.length s - from)) in
            Some (Printf.sprintf "%s: the trees differ from byte %d\n  OCaml: %s\n  March: %s" path at (cut want) (cut got))
          end
        | Some _ -> None)
      mine
  in
  Printf.printf "%d %s inputs, %d accepted\n%!" (List.length mine) group !accepted;
  match bad with
  | [] -> ()
  | _ ->
    failed := true;
    let dir = Lazy.force scratch in
    let shown = List.filteri (fun i _ -> i < (match Sys.getenv_opt "MARCH_TEST_SHOW" with Some n -> int_of_string n | None -> 1)) bad in
    Alcotest.failf "%d of %d %s inputs parse differently (inputs kept in %s). The first:\n%s" (List.length bad)
      (List.length mine) group dir (String.concat "\n" shown)

(* ── MarchParse: the diagnostic of a rejected program ─────────────────── *)

module E = March_errors.Errors

let diag_sections = march_sections "diag"

(* One line per field; `MarchParse.show` prints the same. *)
let esc s =
  let b = Buffer.create (String.length s) in
  String.iter (function '\\' -> Buffer.add_string b "\\\\" | '\n' -> Buffer.add_string b "\\n" | '\r' -> Buffer.add_string b "\\r" | c -> Buffer.add_char b c) s;
  Buffer.contents b

let show_span (s : A.span) = Printf.sprintf "%s %d:%d-%d:%d" (esc s.file) s.start_line s.start_col s.end_line s.end_col

let rec show_fix : E.fix_kind -> string = function
  | FReplace { span; text } -> Printf.sprintf "replace %s \"%s\"" (show_span span) (esc text)
  | FInsert { after_line; text } -> Printf.sprintf "insert %d \"%s\"" after_line (esc text)
  | FDelete { start_line; end_line } -> Printf.sprintf "delete %d-%d" start_line end_line
  | FMulti fs -> "multi [" ^ String.concat "; " (List.map show_fix fs) ^ "]"

let show_diag (d : E.diagnostic) =
  Printf.sprintf "code: %s\nmessage: %s\nspan: %s\n" d.code (esc d.message) (show_span d.span)
  ^ String.concat "" (List.map (fun n -> "note: " ^ esc n ^ "\n") d.notes)
  ^ (match d.fix with
     | Some f -> Printf.sprintf "fix: %s %s\n" (E.string_of_applicability f.tier) (show_fix f.edit)
     | None -> "")
  (* A parse error has no labels and is an error; say so if that changes. *)
  ^ (if d.labels <> [] then "labels\n" else "")
  ^ (if d.severity <> E.Error then "not an error\n" else "")

let ocaml_diag path src =
  match March_parser.Parse.module_ ~filename:path src with
  | Ok _ -> Printf.sprintf "== %s\nOK\n" path
  | Error ds -> Printf.sprintf "== %s\n%s" path (String.concat "" (List.map show_diag ds))

let check_diag group () =
  let table = Lazy.force diag_sections in
  let mine = List.filter (fun (g, _, _) -> g = group) (Lazy.force inputs) in
  if mine = [] then Alcotest.failf "no input in group %s" group;
  let rejected = ref 0 in
  let bad =
    List.filter_map
      (fun (_, path, src) ->
        let want = ocaml_diag path src in
        if not (String.ends_with ~suffix:"\nOK\n" want) then incr rejected;
        match Hashtbl.find_opt table path with
        | None -> Some (Printf.sprintf "%s: the March program printed nothing for it" path)
        | Some got when got <> want -> Some (Printf.sprintf "%s: %s" path (first_difference want got))
        | Some _ -> None)
      mine
  in
  Printf.printf "%d %s inputs, %d rejected\n%!" (List.length mine) group !rejected;
  (* The OCaml side as a file, to diff against diag.out.txt after a failure. *)
  write (Filename.concat (Lazy.force scratch) (Printf.sprintf "diag.want.%s.txt" group))
    (String.concat "" (List.map (fun (_, path, src) -> ocaml_diag path src) mine));
  match bad with
  | [] -> ()
  | _ ->
    failed := true;
    let dir = Lazy.force scratch in
    let shown = List.filteri (fun i _ -> i < (match Sys.getenv_opt "MARCH_TEST_SHOW" with Some n -> int_of_string n | None -> 1)) bad in
    Alcotest.failf "%d of %d %s inputs get a different diagnostic (inputs kept in %s). The first:\n%s" (List.length bad)
      (List.length mine) group dir (String.concat "\n" shown)

(* ── The seam: what selfhost/frontend.march sends the compiler ─────────── *)

module Wire = March_wire

let wire_sections = march_sections "wire"

let ocaml_wire path src =
  match March_parser.Parse.module_ ~filename:path src with
  | Ok m -> Printf.sprintf "== %s\nok\n%s\n" path (Wire.Ast_wire.write_module m)
  | Error [ d ] -> Printf.sprintf "== %s\nerror\n%s\n" path (Wire.Diag_wire.write d)
  | Error ds -> Alcotest.failf "%s: %d diagnostics from one parse" path (List.length ds)

(* The wire text must also read back as the value it was written from: the
   OCaml tree for an accepted program, the diagnostic for a rejected one.
   With the texts equal, that is the March frontend's answer arriving in the
   compiler as exactly what the OCaml parser would have given it. *)
let reads_back path src =
  match March_parser.Parse.module_ ~filename:path src with
  | Ok m -> Wire.Ast_wire.read_module (Wire.Ast_wire.write_module m) = m
  | Error [ d ] -> Wire.Diag_wire.read (Wire.Diag_wire.write d) = d
  | Error _ -> false

let check_wire group () =
  let table = Lazy.force wire_sections in
  let mine = List.filter (fun (g, _, _) -> g = group) (Lazy.force inputs) in
  if mine = [] then Alcotest.failf "no input in group %s" group;
  let accepted = ref 0 in
  let bad =
    List.filter_map
      (fun (_, path, src) ->
        let want = ocaml_wire path src in
        if String.length want > String.length path + 6 && String.sub want (String.length path + 4) 2 = "ok" then incr accepted;
        if not (reads_back path src) then Some (Printf.sprintf "%s: the OCaml wire text does not read back as the value written" path)
        else
          match Hashtbl.find_opt table path with
          | None -> Some (Printf.sprintf "%s: the March program printed nothing for it" path)
          | Some got when got <> want ->
            let n = min (String.length want) (String.length got) in
            let rec first i = if i < n && want.[i] = got.[i] then first (i + 1) else i in
            let at = first 0 in
            let from = max 0 (at - 120) in
            let cut s = String.sub s from (min 260 (String.length s - from)) in
            Some (Printf.sprintf "%s: the wire texts differ from byte %d\n  OCaml: %s\n  March: %s" path at (cut want) (cut got))
          | Some _ -> None)
      mine
  in
  Printf.printf "%d %s inputs, %d accepted\n%!" (List.length mine) group !accepted;
  match bad with
  | [] -> ()
  | _ ->
    failed := true;
    let dir = Lazy.force scratch in
    let shown = List.filteri (fun i _ -> i < (match Sys.getenv_opt "MARCH_TEST_SHOW" with Some n -> int_of_string n | None -> 1)) bad in
    Alcotest.failf "%d of %d %s inputs cross the seam differently (inputs kept in %s). The first:\n%s" (List.length bad)
      (List.length mine) group dir (String.concat "\n" shown)

(* ── The formatter: selfhost/format.march against lib/format ───────────── *)

let format_sections = march_sections "format"

(* What `Format.format_source_checked` gives, as lexdump's `format` mode
   prints it: the text, each line after a `|`; `noparse`; or why the output
   was refused.  [Cmd_format.format_text] tells the last two apart the same
   way. *)
let ocaml_format path src =
  match March_format.Format.format_source_checked ~filename:path src with
  | Ok text ->
    Printf.sprintf "== %s\nok\n%s" path
      (String.concat "" (List.map (fun l -> "|" ^ l ^ "\n") (String.split_on_char '\n' text)))
  | Error why -> (
    match March_parser.Parse.module_ ~filename:path src with
    | Error _ -> Printf.sprintf "== %s\nnoparse\n" path
    | Ok _ -> Printf.sprintf "== %s\nrefused: %s\n" path why)
  | exception e -> Printf.sprintf "== %s\nraised: %s\n" path (Printexc.to_string e)

let check_format group () =
  let table = Lazy.force format_sections in
  let mine = List.filter (fun (g, _, _) -> g = group) (Lazy.force inputs) in
  if mine = [] then Alcotest.failf "no input in group %s" group;
  let formatted = ref 0 and refused = ref 0 in
  let bad =
    List.filter_map
      (fun (_, path, src) ->
        let want = ocaml_format path src in
        let verdict = String.sub want (String.length path + 4) 2 in
        if verdict = "ok" then incr formatted else if verdict = "re" then incr refused;
        match Hashtbl.find_opt table path with
        | None -> Some (Printf.sprintf "%s: the March program printed nothing for it" path)
        | Some got when got <> want -> Some (Printf.sprintf "%s: %s" path (first_difference want got))
        | Some _ -> None)
      mine
  in
  Printf.printf "%d %s inputs, %d formatted, %d refused\n%!" (List.length mine) group !formatted !refused;
  write (Filename.concat (Lazy.force scratch) (Printf.sprintf "format.want.%s.txt" group))
    (String.concat "" (List.map (fun (_, path, src) -> ocaml_format path src) mine));
  (* A refusal is the round-trip check catching a formatter bug: the output
     did not parse, or parsed to another program.  Both formatters agreeing
     on it is not enough for an input somebody wrote.  A damaged copy that is
     refused is only printed: the copies change whenever the corpus does, so
     failing on one would turn an unrelated change red. *)
  let refusals =
    List.filter_map
      (fun (_, path, src) ->
        let want = ocaml_format path src in
        if String.sub want (String.length path + 4) 2 = "re" then Some (String.trim want) else None)
      mine
  in
  (match refusals with
   | [] -> ()
   | _ when group = "damaged" -> List.iter (fun r -> Printf.printf "refused: %s\n%!" r) refusals
   | first :: _ ->
     failed := true;
     Alcotest.failf "the formatter refuses %d of %d %s inputs (inputs kept in %s). The first:\n%s"
       (List.length refusals) (List.length mine) group (Lazy.force scratch) first);
  match bad with
  | [] -> ()
  | _ ->
    failed := true;
    let dir = Lazy.force scratch in
    let shown = List.filteri (fun i _ -> i < (match Sys.getenv_opt "MARCH_TEST_SHOW" with Some n -> int_of_string n | None -> 1)) bad in
    Alcotest.failf "%d of %d %s inputs are formatted differently (inputs kept in %s). The first:\n%s" (List.length bad)
      (List.length mine) group dir (String.concat "\n" shown)

(* The round-trip check on its own.  The formatter's output passes it on
   every input above, so the refusals are never reached there: here each
   source comes with a text that is NOT its formatted form. *)
let verify_cases =
  let src = "mod T do\n  -- first\n  fn f() do 1 end\n  -- second\n  fn g() do 2 end\nend\n" in
  let long = "-- " ^ String.make 70 'x' in
  [ (src, src);
    (src, "mod T do\n  -- first\n  fn f() do 1 end\n  fn g() do 2 end\nend\n");
    (src, "mod T do\n  -- second\n  fn f() do 1 end\n  -- first\n  fn g() do 2 end\nend\n");
    (src, "mod T do\n  -- first\n  fn f() do 1 end\n  -- second\n  fn g() do 2 end\n  -- third\nend\n");
    (src, "mod T do\n  --   first  \n  fn f() do 1 end\n\n\n  -- second\n  fn g() do 2 end\nend\n");
    (src, "mod T do\n  -- first  \t\n  fn f() do 1 end\n\n\n  -- second \n  fn g() do 2 end\nend\n");
    (src, "mod T do\n  -- first\n  fn f() do 1 end\n  -- second\n  fn g() do 3 end\nend\n");
    (src, "mod T do\n  -- first\n  fn f() do 1 end\n  -- second\n  fn g() do 2\nend\n");
    (src, "");
    ("mod T do\n  " ^ long ^ "\n  fn f() do 1 end\nend\n", "mod T do\n  fn f() do 1 end\nend\n");
    ("mod T do\n  {- a\n     block -}\n  fn f() do 1 end\nend\n", "mod T do\n  {- a\n   block -}\n  fn f() do 1 end\nend\n");
    ("mod T do\n  fn f() do 1 +\nend\n", "mod T do\n  fn f() do 1 end\nend\n") ]

let check_verify () =
  let dir = Lazy.force scratch in
  Lazy.force lexdump;
  let cases =
    List.mapi
      (fun i (src, formatted) ->
        let path = Filename.concat dir (Printf.sprintf "in/verify_%04d.march" i) in
        write path src;
        write (path ^ ".fmt") formatted;
        (path, src, formatted))
      verify_cases
  in
  write (Filename.concat dir "verify_list.txt") (String.concat "\n" (List.map (fun (p, _, _) -> p) cases) ^ "\n");
  if sh dir "./lexdump verify verify_list.txt > verify.out.txt 2> verify.err.txt" <> 0 then
    Alcotest.failf "lexdump verify failed:\n%s" (read (Filename.concat dir "verify.err.txt"));
  let want =
    String.concat ""
      (List.map
         (fun (path, src, formatted) ->
           match March_format.Format.verify_format ~filename:path ~src formatted with
           | Ok () -> Printf.sprintf "== %s\nok\n" path
           | Error why -> Printf.sprintf "== %s\nrefused: %s\n" path why)
         cases)
  in
  let refusals = List.length (List.filter (fun l -> String.length l > 7 && String.sub l 0 7 = "refused") (String.split_on_char '\n' want)) in
  Printf.printf "%d pairs, %d refused\n%!" (List.length cases) refusals;
  let got = read (Filename.concat dir "verify.out.txt") in
  if got <> want then begin
    failed := true;
    Alcotest.failf "the round-trip checks disagree (inputs kept in %s): %s" dir (first_difference want got)
  end

(* ── A parse diagnostic as text: selfhost/render.march ─────────────────── *)

let render_sections = march_sections "render"

(* [Errors.render_diagnostic] says where a code's explain page is only the
   first time it renders that code; the March side starts each file anew. *)
let ocaml_render path src =
  match March_parser.Parse.module_ ~filename:path src with
  | Ok _ -> Printf.sprintf "== %s\nOK\n" path
  | Error ds ->
    Hashtbl.reset E.explain_hints_shown;
    let text = String.concat "\n" (List.map (fun d -> E.render_diagnostic ~src ~filename:path d) ds) in
    Printf.sprintf "== %s\n%s" path (String.concat "" (List.map (fun l -> "|" ^ l ^ "\n") (String.split_on_char '\n' text)))

let check_render group () =
  let table = Lazy.force render_sections in
  let mine = List.filter (fun (g, _, _) -> g = group) (Lazy.force inputs) in
  if mine = [] then Alcotest.failf "no input in group %s" group;
  let rejected = ref 0 in
  let bad =
    List.filter_map
      (fun (_, path, src) ->
        let want = ocaml_render path src in
        if not (String.ends_with ~suffix:"\nOK\n" want) then incr rejected;
        match Hashtbl.find_opt table path with
        | None -> Some (Printf.sprintf "%s: the March program printed nothing for it" path)
        | Some got when got <> want -> Some (Printf.sprintf "%s: %s" path (first_difference want got))
        | Some _ -> None)
      mine
  in
  Printf.printf "%d %s inputs, %d rejected\n%!" (List.length mine) group !rejected;
  match bad with
  | [] -> ()
  | _ ->
    failed := true;
    let dir = Lazy.force scratch in
    let shown = List.filteri (fun i _ -> i < (match Sys.getenv_opt "MARCH_TEST_SHOW" with Some n -> int_of_string n | None -> 1)) bad in
    Alcotest.failf "%d of %d %s inputs are rendered differently (inputs kept in %s). The first:\n%s" (List.length bad)
      (List.length mine) group dir (String.concat "\n" shown)

(* ── Through the seam: the compiler's own parse entry points ────────────── *)

(* selfhost/frontend.march, compiled: the program MARCH_FRONTEND names. *)
let frontend =
  lazy
    (let dir = Lazy.force scratch in
     let source = Filename.concat (resolve "MARCH_TEST_SELFHOST_DIR") "frontend.march" in
     let status =
       sh dir "%s --compile -o frontend %s > frontend_compile.txt 2>&1" (Filename.quote (resolve "MARCH_TEST_BIN")) (Filename.quote source)
     in
     if status <> 0 then Alcotest.failf "%s did not compile:\n%s" source (read (Filename.concat dir "frontend_compile.txt"));
     Filename.concat dir "frontend")

(* [f ()] with MARCH_FRONTEND set to [exe]; empty again afterwards, so no
   compiler this test starts later inherits it. *)
let through exe f =
  Unix.putenv "MARCH_FRONTEND" exe;
  Fun.protect ~finally:(fun () -> Unix.putenv "MARCH_FRONTEND" "") f

type lexbuf_answer = Tree of March_ast.Ast.module_ | Raised of string

let of_lexbuf path src =
  let lexbuf = Lexing.from_string src in
  lexbuf.lex_curr_p <- { lexbuf.lex_curr_p with pos_fname = path };
  match March_parser.Parse.module_of_lexbuf lexbuf with
  | m -> Tree m
  | exception (Failure _ as e) -> raise e
  | exception e -> Raised (Printexc.to_string e)

(* [Parse.module_] and [Parse.module_of_lexbuf], called in this process with
   the March frontend behind them, must give what they give without it: the
   same tree, the same diagnostic, the same exception. *)
let check_seam group () =
  let exe = Lazy.force frontend in
  let mine = List.filter (fun (g, _, _) -> g = group) (Lazy.force inputs) in
  if mine = [] then Alcotest.failf "no input in group %s" group;
  let bad =
    List.filter_map
      (fun (_, path, src) ->
        let want = March_parser.Parse.module_ ~filename:path src in
        let got = through exe (fun () -> March_parser.Parse.module_ ~filename:path src) in
        let want_lb = of_lexbuf path src in
        let got_lb = through exe (fun () -> of_lexbuf path src) in
        if want <> got then Some (path ^ ": Parse.module_ answers differently through the March frontend")
        else if want_lb <> got_lb then Some (path ^ ": Parse.module_of_lexbuf answers differently through the March frontend")
        else None)
      mine
  in
  Printf.printf "%d %s inputs, through both entry points\n%!" (List.length mine) group;
  match bad with
  | [] -> ()
  | first :: _ ->
    failed := true;
    Alcotest.failf "%d of %d %s inputs (inputs kept in %s). The first:\n%s" (List.length bad) (List.length mine) group
      (Lazy.force scratch) first

(* The caller's wording of the generic syntax error crosses too, and only
   replaces the generic message. *)
let check_seam_stuck () =
  let exe = Lazy.force frontend in
  List.iter
    (fun src ->
      let want = March_parser.Parse.module_ ~filename:"s.march" ~stuck:"Stuck, in other words:" src in
      let got = through exe (fun () -> March_parser.Parse.module_ ~filename:"s.march" ~stuck:"Stuck, in other words:" src) in
      if want <> got then begin failed := true; Alcotest.failf "the answers differ with ~stuck on %S" src end)
    [ "mod T do\n  fn f() do 1 + end\nend\n"; "mod T do\n  fn f() do 1; 2 end\nend\n"; "mod T do\n  fn f() do ) end\nend\n"; "mod T do end\n" ]

(* The other entry points, through the program: selfhost/test/test_inproc.ml
   compares them on thousands of texts through the library, which shares the
   parser; here each one crosses as text, in its two forms. *)
let check_seam_entries () =
  let exe = Lazy.force frontend in
  let module P = March_parser.Parse in
  let same name f = if f () <> through exe f then begin failed := true; Alcotest.failf "%s answers differently through the March frontend" name end in
  let raising f src () =
    match f (P.lexbuf_of_string ~filename:"r.march" src) with
    | v -> Ok v
    | exception (Failure _ as e) -> raise e
    | exception e -> Error (Printexc.to_string e)
  in
  List.iter
    (fun src ->
      let filename = "r.march" and stuck = "Stuck, in other words:" in
      let at name = Printf.sprintf "%s on %S" name src in
      same (at "Parse.expr") (fun () -> P.expr ~filename ~stuck src);
      same (at "Parse.ty") (fun () -> P.ty ~filename ~stuck src);
      same (at "Parse.repl_input") (fun () -> P.repl_input ~filename ~stuck src);
      same (at "Parse.repl_sequence") (fun () -> P.repl_sequence ~filename ~stuck src);
      same (at "Parse.expr_of_lexbuf") (raising P.expr_of_lexbuf src);
      same (at "Parse.ty_of_lexbuf") (raising P.ty_of_lexbuf src);
      same (at "Parse.repl_input_of_lexbuf") (raising P.repl_input_of_lexbuf src);
      same (at "Parse.repl_sequence_of_lexbuf") (raising P.repl_sequence_of_lexbuf src))
    [ ""; "x = 1"; "1 +"; "f(1, \"a\\n\", 1.0e999)"; "let x = 1"; "let? x = Ok(1)"; "let* x = [1]"; "fn f(x) do x end\nf(1)"; "fn x -> x";
      "Int"; "List(Int) -> a"; "1; 2"; "\"open"; "if a do 1 end" ]

(* A frontend that cannot be run, or answers with something else than wire
   text, is an error, never a quiet return to the OCaml parser. *)
let check_seam_broken () =
  let dir = Lazy.force scratch in
  let script name body =
    let path = Filename.concat dir name in
    write path ("#!/bin/sh\n" ^ body ^ "\n");
    ignore (Sys.command ("chmod +x " ^ Filename.quote path));
    path
  in
  let src = "mod T do\n  fn f() do 1 end\nend\n" in
  List.iter
    (fun (what, exe) ->
      match through exe (fun () -> March_parser.Parse.module_ ~filename:"b.march" src) with
      | exception Failure _ -> ()
      | Ok _ | Error _ -> failed := true; Alcotest.failf "a frontend that %s was not reported" what)
    [ "does not exist", Filename.concat dir "no-such-frontend";
      "exits with an error", script "fe_exit.sh" "exit 3";
      "prints no answer", script "fe_empty.sh" "exit 0";
      "prints something else", script "fe_junk.sh" "echo garbage";
      "prints half a tree", script "fe_half.sh" "echo ok; echo '( ( \"T\" ( \"b.march\" 1 4'" ]

let cleanup () = ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote (Lazy.force scratch))))

(* The filter renames tokens and drops newlines.  It never moves a token, so
   apart from newlines the filtered stream has the lexer's own positions, one
   for one.  (Equality of the two filters cannot show this: both had the bug.)
   A lexer error can lose tokens read ahead, so the shorter list decides. *)
let positions ~filtered src =
  let lexbuf = Lexing.from_string src in
  L.interp_depth := 0;
  L.interp_triple := false;
  let token = if filtered then March_parser.Token_filter.make L.token else L.token in
  let rec go acc =
    match token lexbuf with
    | P.NL -> go acc
    | tok ->
      let acc = (pos lexbuf.lex_start_p ^ "-" ^ pos lexbuf.lex_curr_p, name tok) :: acc in
      if tok = P.EOF then List.rev acc else go acc
    | exception (L.Lexer_error _ | L.Lexer_error_fix _ | March_errors.Errors.ParseError _) -> List.rev acc
  in
  go []

let check_positions () =
  let bad = ref [] and tokens = ref 0 in
  let check path src =
    let rec go = function
      | (want, _) :: xs, (got, tok) :: ys ->
        incr tokens;
        if want = got then go (xs, ys)
        else bad := Printf.sprintf "%s: %s is at %s, the lexer says %s" path tok got want :: !bad
      | _ -> ()
    in
    go (positions ~filtered:false src, positions ~filtered:true src)
  in
  List.iteri (fun i src -> check (Printf.sprintf "filter case %d" i) src) filter_cases;
  List.iter (fun path -> check path (read path)) (corpus ());
  Printf.printf "%d tokens\n" !tokens;
  match List.rev !bad with
  | [] -> ()
  | first :: _ -> Alcotest.failf "a token moved in %d inputs. The first:\n%s" (List.length !bad) first

let () =
  at_exit (fun () -> if (not !failed) && Sys.getenv_opt "MARCH_TEST_KEEP" = None then cleanup ());
  Alcotest.run "selfhost"
    [ ( "lexer",
        [ Alcotest.test_case "every keyword" `Quick (check_group ~filtered:false "keywords");
          Alcotest.test_case "hard cases" `Quick (check_group ~filtered:false "hard");
          Alcotest.test_case "the corpus" `Quick (check_group ~filtered:false "corpus");
          Alcotest.test_case "damaged copies" `Quick (check_group ~filtered:false "damaged") ] );
      ( "filter",
        [ Alcotest.test_case "every keyword" `Quick (check_group ~filtered:true "keywords");
          Alcotest.test_case "hard cases" `Quick (check_group ~filtered:true "hard");
          Alcotest.test_case "filter cases" `Quick (check_group ~filtered:true "filter");
          Alcotest.test_case "the corpus" `Quick (check_group ~filtered:true "corpus");
          Alcotest.test_case "damaged copies" `Quick (check_group ~filtered:true "damaged");
          Alcotest.test_case "every token is where the lexer put it" `Quick check_positions ] );
      ( "parser",
        [ Alcotest.test_case "every keyword" `Quick (check_parse "keywords");
          Alcotest.test_case "hard cases" `Quick (check_parse "hard");
          Alcotest.test_case "filter cases" `Quick (check_parse "filter");
          Alcotest.test_case "parser cases" `Quick (check_parse "parser");
          Alcotest.test_case "error cases" `Quick (check_parse "errors");
          Alcotest.test_case "deep trees" `Quick (check_parse "deep");
          Alcotest.test_case "the corpus" `Quick (check_parse "corpus");
          Alcotest.test_case "damaged copies" `Quick (check_parse "damaged") ] );
      ( "errors",
        [ Alcotest.test_case "every keyword" `Quick (check_diag "keywords");
          Alcotest.test_case "hard cases" `Quick (check_diag "hard");
          Alcotest.test_case "filter cases" `Quick (check_diag "filter");
          Alcotest.test_case "parser cases" `Quick (check_diag "parser");
          Alcotest.test_case "error cases" `Quick (check_diag "errors");
          Alcotest.test_case "deep trees" `Quick (check_diag "deep");
          Alcotest.test_case "the corpus" `Quick (check_diag "corpus");
          Alcotest.test_case "damaged copies" `Quick (check_diag "damaged") ] );
      ( "format",
        [ Alcotest.test_case "every keyword" `Quick (check_format "keywords");
          Alcotest.test_case "hard cases" `Quick (check_format "hard");
          Alcotest.test_case "filter cases" `Quick (check_format "filter");
          Alcotest.test_case "parser cases" `Quick (check_format "parser");
          Alcotest.test_case "error cases" `Quick (check_format "errors");
          Alcotest.test_case "formatter cases" `Quick (check_format "fmt");
          Alcotest.test_case "the corpus" `Quick (check_format "corpus");
          Alcotest.test_case "damaged copies" `Quick (check_format "damaged");
          Alcotest.test_case "the round-trip check" `Quick check_verify ] );
      ( "render",
        [ Alcotest.test_case "hard cases" `Quick (check_render "hard");
          Alcotest.test_case "filter cases" `Quick (check_render "filter");
          Alcotest.test_case "parser cases" `Quick (check_render "parser");
          Alcotest.test_case "error cases" `Quick (check_render "errors");
          Alcotest.test_case "the corpus" `Quick (check_render "corpus");
          Alcotest.test_case "damaged copies" `Quick (check_render "damaged") ] );
      ( "wire",
        [ Alcotest.test_case "every keyword" `Quick (check_wire "keywords");
          Alcotest.test_case "hard cases" `Quick (check_wire "hard");
          Alcotest.test_case "filter cases" `Quick (check_wire "filter");
          Alcotest.test_case "parser cases" `Quick (check_wire "parser");
          Alcotest.test_case "error cases" `Quick (check_wire "errors");
          Alcotest.test_case "deep trees" `Quick (check_wire "deep");
          Alcotest.test_case "the corpus" `Quick (check_wire "corpus");
          Alcotest.test_case "damaged copies" `Quick (check_wire "damaged") ] );
      ( "seam",
        [ Alcotest.test_case "every keyword" `Quick (check_seam "keywords");
          Alcotest.test_case "hard cases" `Quick (check_seam "hard");
          Alcotest.test_case "filter cases" `Quick (check_seam "filter");
          Alcotest.test_case "parser cases" `Quick (check_seam "parser");
          Alcotest.test_case "error cases" `Quick (check_seam "errors");
          Alcotest.test_case "deep trees" `Quick (check_seam "deep");
          Alcotest.test_case "the caller's stuck text" `Quick check_seam_stuck;
          Alcotest.test_case "the other entry points" `Quick check_seam_entries;
          Alcotest.test_case "a broken frontend is reported" `Quick check_seam_broken ] );
      ( "ast",
        [ Alcotest.test_case "show_ty on generated types" `Quick test_ast; Alcotest.test_case "the AST as JSON" `Quick test_json ] ) ]
