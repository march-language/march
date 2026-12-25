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

let damaged_count = 3000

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
     @ List.mapi (generated "filter") filter_cases @ damaged)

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
   the March type.  `nm`, `sp` and `lst` are helpers of the generated program. *)
let m_str s =
  let b = Buffer.create 16 in
  String.iter (fun c -> if c = '"' || c = '\\' || c = '$' then Printf.bprintf b "\\%c" c else Buffer.add_char b c) s;
  "\"" ^ Buffer.contents b ^ "\""

let m_list f xs = List.fold_right (fun x acc -> Printf.sprintf "Cons(%s, %s)" (f x) acc) xs "Nil"
let m_name (n : A.name) = Printf.sprintf "nm(%s)" (m_str n.txt)
let m_opt f = function None -> "None" | Some x -> Printf.sprintf "Some(%s)" (f x)

let rec m_expr : A.expr -> string = function
  | ELit (LitBool b, _) -> Printf.sprintf "ELit(AstLitBool(%b), sp())" b
  | EVar n -> Printf.sprintf "EVar(%s)" (m_name n)
  | EApp (f, args, _) -> Printf.sprintf "EApp(%s, %s, sp())" (m_expr f) (m_list m_expr args)
  | _ -> failwith "m_expr: not generated"

let m_lin : A.linearity -> string = function
  | Unrestricted -> "LinUnrestricted" | Linear -> "LinLinear" | Affine -> "LinAffine" | Ghost -> "LinGhost"

let m_needs : A.needs_elem -> string = function
  | NeedsVar n -> Printf.sprintf "NeedsVar(%s)" (m_name n)
  | NeedsScope (path, scope) -> Printf.sprintf "NeedsScope(%s, %s)" (m_list m_name path) (m_opt m_str scope)

let rec m_ty : A.ty -> string = function
  | TyCon (n, args) -> Printf.sprintf "TyCon(%s, %s)" (m_name n) (m_list m_ty args)
  | TyVar n -> Printf.sprintf "TyVar(%s)" (m_name n)
  | TyArrow (a, b) -> Printf.sprintf "TyArrow(%s, %s)" (m_ty a) (m_ty b)
  | TyTuple ts -> Printf.sprintf "TyTuple(%s)" (m_list m_ty ts)
  | TyRecord fs -> Printf.sprintf "TyRecord(%s)" (m_list (fun (n, t) -> Printf.sprintf "(%s, %s)" (m_name n) (m_ty t)) fs)
  | TyLinear (l, t) -> Printf.sprintf "TyLinear(%s, %s)" (m_lin l) (m_ty t)
  | TyScoped t -> Printf.sprintf "TyScoped(%s)" (m_ty t)
  | TyNeeds (t, es) -> Printf.sprintf "TyNeeds(%s, %s)" (m_ty t) (m_list m_needs es)
  | TyNat n -> Printf.sprintf "TyNat(%d)" n
  | TyNatOp (op, a, b) -> Printf.sprintf "TyNatOp(%s, %s, %s)" (match op with NatAdd -> "NatAdd" | NatMul -> "NatMul") (m_ty a) (m_ty b)
  | TyChan (r, p) -> Printf.sprintf "TyChan(%s, %s)" (m_name r) (m_name p)
  | TyRefine (t, binder, e) -> Printf.sprintf "TyRefine(%s, %s, %s)" (m_ty t) (m_opt m_name binder) (m_expr e)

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

let cleanup () = ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote (Lazy.force scratch))))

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
          Alcotest.test_case "damaged copies" `Quick (check_group ~filtered:true "damaged") ] );
      ("ast", [ Alcotest.test_case "show_ty on generated types" `Quick test_ast ]) ]
