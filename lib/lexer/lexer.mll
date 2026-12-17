(** March lexer — ocamllex specification. *)
{
open March_parser.Parser

exception Lexer_error of string

(** A lexer error the lexer can also repair: [replace] is what the
    offending lexeme should become ([Parse.run] turns it into an
    [Errors.FReplace] over the lexeme), [code] its diagnostic code and
    [note] the one-line explanation. D4 (diagnostics plan §8): the `;`
    separator is caught here, at the character, because it never reaches
    the grammar. *)
exception Lexer_error_fix of { msg : string; code : string; note : string; replace : string }

(** Brace depth inside a string interpolation expression `${ ... }`.
    0 means we are NOT inside an interpolation.  When `${` is seen in a
    string literal, depth is set to 1; each `{` increments it; `}` that
    would bring it below 1 closes the interpolation. *)
let interp_depth = ref 0
(* Whether the current interpolation is inside a triple-quoted string. *)
let interp_triple = ref false

(** Start position of the string literal currently being read.

    A string is lexed by handing off from the main [token] rule to the
    [read_string] / [read_triple_string] sub-rules, which then recurse once per
    character or escape.  Every re-entry into a rule makes ocamllex reset
    [lex_start_p] to the current lexeme, so by the time the closing quote is
    matched and [STRING] is returned, [lex_start_p] points at the *closing*
    quote — a 1-column span.  Menhir builds [ELit (LitString _, span)] from
    that, so slicing source text by a string literal's span yielded a lone
    quote character.

    We record the opening quote's position on handoff and restore it in the
    actions that actually produce a token, so the span covers the whole
    literal.  [Token_filter] reads [lex_start_p] immediately after each lexer
    call, so patching it in the action is enough for the value to reach the
    parser. *)
let string_start_p = ref Lexing.dummy_pos

(* Restore the opening-quote position recorded at handoff, then yield [tok]. *)
let with_string_start lexbuf tok =
  lexbuf.Lexing.lex_start_p <- !string_start_p;
  tok

let keyword_table = Hashtbl.create 32
let () =
  List.iter
    (fun (kw, tok) -> Hashtbl.add keyword_table kw tok)
    [
      ("fn", FN);
      ("let", LET);
      ("do", DO);
      ("end", END);
      ("if", IF);
      ("restrict", RESTRICT);
      ("mock", MOCK);
      ("then", THEN);
      ("else", ELSE);
      ("match", MATCH);
      ("with", WITH);
      ("when", WHEN);
      ("type", TYPE);
      ("mod", MOD);
      ("actor", ACTOR);
      ("on", ON);
      ("send", SEND);
      ("spawn", SPAWN);
      ("state", STATE);
      ("init", INIT);
      ("protocol", PROTOCOL);
      ("loop", LOOP);
      ("true", BOOL true);
      ("false", BOOL false);
      ("linear", LINEAR);
      ("affine", AFFINE);
      ("interface", INTERFACE);
      ("impl", IMPL);
      ("sig", SIG);
      ("extern", EXTERN);
      ("as", AS);
      ("use", USE);
      ("needs", NEEDS);
      ("dbg", DBG);
      ("doc", DOC);
      ("supervise", SUPERVISE);
      ("strategy", STRATEGY);
      ("max_restarts", MAX_RESTARTS);
      ("within", WITHIN);
      ("restart",   RESTART);
      ("backoff",   BACKOFF);
      ("shutdown",  SHUTDOWN);
      (* `may` and `or` are SOFT keywords: Token_filter demotes them back to
         identifiers unless `crash` follows on the same line (`may crash C`,
         `... : T or crash do`), the two crash-branch forms of a protocol step. *)
      ("may",       MAY);
      ("or",        ORWORD);
      (* `role` is SOFT too: it opens a protocol's grant line (`role Ledger
         needs IO.FileWrite`) only when an uppercase name follows; `role` as
         an identifier (`let role = ...`, `role.name`, `f(role)`) demotes. *)
      ("role",      ROLE);
      ("permanent", PERMANENT);
      ("transient", TRANSIENT);
      ("temporary", TEMPORARY);
      ("one_for_one", ONE_FOR_ONE);
      ("one_for_all", ONE_FOR_ALL);
      ("rest_for_one", REST_FOR_ONE);
      ("requires", REQUIRES);
      ("import", IMPORT);
      ("invariant", INVARIANT);
      ("alias", ALIAS);
      ("only", ONLY);
      ("except", EXCEPT);
      ("derive", DERIVE);
      ("satisfy", SATISFY);
      ("for", FOR);
      ("in", IN);
      ("opaque", OPAQUE);
      ("resource", RESOURCE);
      ("pfn", PFN);
      ("ptype", PTYPE);
      ("app", APP);
      ("on_start", ON_START);
      ("on_stop",  ON_STOP);
      ("choose", CHOOSE);
      ("by",     BY);
      ("offer",  OFFER);
      ("test",      TEST);
      ("describe",  DESCRIBE);
      ("assert",    ASSERT);
      ("setup",     SETUP);
      ("setup_all", SETUP_ALL);
      ("always_linear", ALWAYSLINEAR);
      ("always_affine", ALWAYSAFFINE);
      ("tag",           TAG);
      ("transitions",   TRANSITIONS);
      ("via",           VIA);
    ]
}

let whitespace = [' ' '\t']+
let newline = '\r' | '\n' | "\r\n"
let digit = ['0'-'9']
let alpha = ['a'-'z' 'A'-'Z' '_']
let ident = alpha (alpha | digit | '\'')*
let atom_name = ['a'-'z'] (alpha | digit)*
let hex_digit = ['0'-'9' 'a'-'f' 'A'-'F']

rule token = parse
  | whitespace    { token lexbuf }
  | newline       { Lexing.new_line lexbuf; NL }
  | "--"          { line_comment lexbuf }
  | "{-"          { block_comment 0 lexbuf }
  | digit+ '.' digit+ (['e' 'E'] ['+' '-']? digit+)? as f { FLOAT (float_of_string f) }
  | digit+ as n   {
      (* March integers are 63-bit (OCaml int).  An out-of-range literal would
         crash int_of_string with an uncaught Failure; raise a positioned
         ParseError instead so the frontend reports a clean diagnostic. *)
      match int_of_string_opt n with
      | Some v -> INT v
      | None when Sys.int_size < 63 ->
        (* The browser REPL (js_of_ocaml, 32-bit int): native March accepts
           this literal, so name the host's limit, not March's. *)
        raise (March_errors.Errors.ParseError
          (Printf.sprintf
             "Integer literal `%s` exceeds the browser REPL's %d-bit Int \
              (max %d); native March allows up to 4611686018427387903"
             n Sys.int_size max_int,
           Some "Run this with a native March install, or use a smaller literal.",
           Lexing.lexeme_start_p lexbuf))
      | None ->
        raise (March_errors.Errors.ParseError
          (Printf.sprintf
             "Integer literal `%s` exceeds the maximum March integer (%d)"
             n max_int,
           Some "March integers are 63-bit; use a smaller literal or parse at \
                 runtime with string_to_int.",
           Lexing.lexeme_start_p lexbuf)) }
  | "\"\"\""      { string_start_p := Lexing.lexeme_start_p lexbuf;
                    read_triple_string (Buffer.create 64) lexbuf }
  | '"'           { string_start_p := Lexing.lexeme_start_p lexbuf;
                    read_string (Buffer.create 16) lexbuf }
  | ':' (atom_name as a) { ATOM a }
  | '('           { LPAREN }
  | ')'           { RPAREN }
  | '{'           { if !interp_depth > 0 then incr interp_depth; LBRACE }
  | '}'           {
      if !interp_depth > 0 then begin
        decr interp_depth;
        if !interp_depth = 0 then
          (* Closing brace of interpolation — resume reading the string *)
          if !interp_triple then
            read_triple_string_interp (Buffer.create 64) lexbuf
          else
            read_string_interp (Buffer.create 16) lexbuf
        else
          RBRACE
      end else
        RBRACE
    }
  | '['           { LBRACKET }
  | ']'           { RBRACKET }
  | '@'           { AT }
  | "->"          { ARROW }
  | "<-"          { GETS }
  | "|>"          { PIPE_ARROW }
  | "\\\\"        { DSLASH }
  | '='           { EQUALS }
  | ':'           { COLON }
  | ','           { COMMA }
  | '|'           { PIPE }
  | ".."          { DOTDOT }
  | '.'           { DOT }
  | "++"          { PLUSPLUS }
  | "+."          { PLUSDOT }
  | "-."          { MINUSDOT }
  | "*."          { STARDOT }
  | "/."          { SLASHDOT }
  | '+'           { PLUS }
  | '-'           { MINUS }
  | '*'           { STAR }
  | '/'           { SLASH }
  | '%'           { PERCENT }
  | '<'           { LT }
  | '>'           { GT }
  | "=="          { EQEQ }
  | "!="          { NEQ }
  | "<="          { LEQ }
  | ">="          { GEQ }
  | "&&"          { AND }
  | "||"          { OR }
  | '!'           { BANG }
  | '_'           { UNDERSCORE }
  | '?'           { QUESTION }
  | '~' (['A'-'Z'] as c) { SIGIL_PREFIX (String.make 1 c) }
  | '~' (['a'-'z'] ['a'-'z' '0'-'9' '_']* as name) { SIGIL_PREFIX name }
  | "proof" [' ' '\t']+ "cap" { PROOFCAP }
  | "cap" [' ' '\t']+ "no_panic"      { CAP_NO_PANIC }
  | "cap" [' ' '\t']+ "pure"          { CAP_PURE }
  | "cap" [' ' '\t']+ "no_extern"     { CAP_NO_EXTERN }
  | "cap" [' ' '\t']+ "deterministic" { CAP_DETERMINISTIC }
  | "cap" [' ' '\t']+ "no_alloc"      { CAP_NO_ALLOC }
  | "cap" [' ' '\t']+ "verified"      { CAP_VERIFIED }
  | "cap" [' ' '\t']+ "total"         { CAP_TOTAL }
  | ident as id   {
      match Hashtbl.find_opt keyword_table id with
      | Some tok -> tok
      | None ->
        if id.[0] >= 'A' && id.[0] <= 'Z'
        then UPPER_IDENT id
        else LOWER_IDENT id
    }
  | eof           { EOF }
  (* `;` between expressions is the one Elixir/ML habit that fails before
     the grammar sees it. Name it, and fix it: [Parse.run] replaces the `;`
     (and the blanks after it) with a newline, or deletes a trailing one. *)
  | ';'           { raise (Lexer_error_fix
                             { msg = "Unexpected `;`: March separates expressions \
                                      with newlines, not semicolons.";
                               code = March_errors.Code.semicolon_separator;
                               note = "Put each expression on its own line.";
                               replace = "\n" }) }
  | _ as c        { raise (Lexer_error (Printf.sprintf "Unexpected character: %c" c)) }

and line_comment = parse
  | newline       { Lexing.new_line lexbuf; NL }
  | eof           { EOF }
  | _             { line_comment lexbuf }

and block_comment depth = parse
  | "{-"          { block_comment (depth + 1) lexbuf }
  | "-}"          { if depth = 0 then token lexbuf else block_comment (depth - 1) lexbuf }
  | newline       { Lexing.new_line lexbuf; block_comment depth lexbuf }
  | eof           { raise (Lexer_error "Unterminated block comment") }
  | _             { block_comment depth lexbuf }

and read_string buf = parse
  | '"'           { with_string_start lexbuf (STRING (Buffer.contents buf)) }
  | "${"          {
      (* Begin a string interpolation: emit INTERP_START carrying the prefix *)
      interp_depth := 1;
      interp_triple := false;
      with_string_start lexbuf (INTERP_START (Buffer.contents buf))
    }
  | "\\n"         { Buffer.add_char buf '\n'; read_string buf lexbuf }
  | "\\t"         { Buffer.add_char buf '\t'; read_string buf lexbuf }
  | "\\r"         { Buffer.add_char buf '\r'; read_string buf lexbuf }
  | "\\b"         { Buffer.add_char buf '\b'; read_string buf lexbuf }
  | "\\f"         { Buffer.add_char buf '\012'; read_string buf lexbuf }
  | "\\0"         { Buffer.add_char buf '\000'; read_string buf lexbuf }
  | "\\\\"        { Buffer.add_char buf '\\'; read_string buf lexbuf }
  | "\\\""        { Buffer.add_char buf '"'; read_string buf lexbuf }
  | "\\$"         { Buffer.add_char buf '$'; read_string buf lexbuf }
  | "\\x" (hex_digit hex_digit as hex)
                  { Buffer.add_char buf (Char.chr (int_of_string ("0x" ^ hex)));
                    read_string buf lexbuf }
  | '\\' (_ as c) { raise (Lexer_error (Printf.sprintf "Invalid escape sequence: \\%c" c)) }
  | eof           { raise (Lexer_error "Unterminated string literal") }
  | '\n'          { Lexing.new_line lexbuf; Buffer.add_char buf '\n'; read_string buf lexbuf }
  | _ as c        { Buffer.add_char buf c; read_string buf lexbuf }

(** Resume reading a string literal after the closing `}` of an interpolation. *)
(** Triple-quoted string: """..."""  — interpolation and newlines preserved. *)
and read_triple_string buf = parse
  | "\"\"\""      { with_string_start lexbuf (STRING (Buffer.contents buf)) }
  | "${"          {
      interp_depth := 1;
      interp_triple := true;
      with_string_start lexbuf (INTERP_START (Buffer.contents buf))
    }
  | "\\$"         { Buffer.add_char buf '$'; read_triple_string buf lexbuf }
  | newline       { Lexing.new_line lexbuf; Buffer.add_char buf '\n'; read_triple_string buf lexbuf }
  | eof           { raise (Lexer_error "Unterminated triple-quoted string") }
  | _ as c        { Buffer.add_char buf c; read_triple_string buf lexbuf }

(** Resume reading a triple-quoted string after the closing `}` of an interpolation. *)
and read_triple_string_interp buf = parse
  | "\"\"\""      { INTERP_END (Buffer.contents buf) }
  | "${"          {
      interp_depth := 1;
      interp_triple := true;
      INTERP_MID (Buffer.contents buf)
    }
  | "\\$"         { Buffer.add_char buf '$'; read_triple_string_interp buf lexbuf }
  | newline       { Lexing.new_line lexbuf; Buffer.add_char buf '\n'; read_triple_string_interp buf lexbuf }
  | eof           { raise (Lexer_error "Unterminated triple-quoted string interpolation") }
  | _ as c        { Buffer.add_char buf c; read_triple_string_interp buf lexbuf }

and read_string_interp buf = parse
  | '"'           { INTERP_END (Buffer.contents buf) }
  | "${"          {
      (* Another interpolation segment *)
      interp_depth := 1;
      interp_triple := false;
      INTERP_MID (Buffer.contents buf)
    }
  | "\\n"         { Buffer.add_char buf '\n'; read_string_interp buf lexbuf }
  | "\\t"         { Buffer.add_char buf '\t'; read_string_interp buf lexbuf }
  | "\\r"         { Buffer.add_char buf '\r'; read_string_interp buf lexbuf }
  | "\\b"         { Buffer.add_char buf '\b'; read_string_interp buf lexbuf }
  | "\\f"         { Buffer.add_char buf '\012'; read_string_interp buf lexbuf }
  | "\\0"         { Buffer.add_char buf '\000'; read_string_interp buf lexbuf }
  | "\\\\"        { Buffer.add_char buf '\\'; read_string_interp buf lexbuf }
  | "\\\""        { Buffer.add_char buf '"'; read_string_interp buf lexbuf }
  | "\\$"         { Buffer.add_char buf '$'; read_string_interp buf lexbuf }
  | "\\x" (hex_digit hex_digit as hex)
                  { Buffer.add_char buf (Char.chr (int_of_string ("0x" ^ hex)));
                    read_string_interp buf lexbuf }
  | '\\' (_ as c) { raise (Lexer_error (Printf.sprintf "Invalid escape sequence: \\%c" c)) }
  | eof           { raise (Lexer_error "Unterminated string interpolation") }
  | '\n'          { Lexing.new_line lexbuf; Buffer.add_char buf '\n'; read_string_interp buf lexbuf }
  | _ as c        { Buffer.add_char buf c; read_string_interp buf lexbuf }
