(** Contextual newline filter for the March parser.

    The lexer emits [NL] for every newline. This filter sits between
    the lexer and the parser, passing [NL] tokens through only when
    inside a [match ... do ... end] body at the outermost nesting
    level. Everywhere else, [NL] tokens are silently consumed.

    Inside match bodies:
    - NL after ARROW is suppressed (arm body continuation, including
      multiple NLs from comment lines between -> and the body)
    - When in an arm body, NL is suppressed unless the next non-NL
      tokens form a new pattern->... arm (detected via lookahead)
    - NL immediately before END is suppressed
    This gives the parser a clean stream: [DO NL branch NL branch END]. *)

(* [With] marks the block opened by a monadic `with pat <- e do ... end`.
   It behaves like [Block] inside the body (newlines swallowed), but its
   [else] arms are match-style: at the [else] keyword the context is promoted
   to [Match] so newlines separate the arms (see the ELSE handler). *)
type context = Match | Block | Paren | With

(* Per-match state for tracking whether we're inside an arm body *)
type match_state = {
  mutable ms_suppress_nl : bool;  (* suppress NLs after ARROW *)
  mutable ms_in_arm_body : bool;  (* inside arm body (past first token after ARROW) *)
  ms_is_choose : bool;            (* a protocol `choose by R: ... end` block: an
                                     arm starts with a lower-case LABEL, never an
                                     upper-case role, so `A -> B : T` on a new line
                                     is the branch's next STEP, not a new arm
                                     (2026-09-20: a branch's second message step
                                     used to be read as an arm and fail to parse);
                                     likewise a LABELLED step `tick: A -> B : T`,
                                     told apart by its COLON (2026-09-23) *)
  ms_is_cond : bool;              (* cond form (`match do ... end`, no scrutinee):
                                     arm "patterns" are full boolean expressions,
                                     so the new-arm lookahead must not bail on the
                                     operators those expressions legitimately use *)
}

(* A token together with the lexbuf positions it was lexed at.
   Saved so that when a token is re-queued after lookahead, the
   parser sees the correct source location rather than the position
   the lexbuf has advanced to. *)
type tok_with_pos = {
  tok     : Parser.token;
  start_p : Lexing.position;
  curr_p  : Lexing.position;
}

let make (base_lexer : Lexing.lexbuf -> Parser.token) : Lexing.lexbuf -> Parser.token =
  (* Contextual test-DSL keywords. `test`/`describe` are keywords only when
     immediately followed by a STRING (`test "name" do` / `describe "name" do`),
     and `setup`/`setup_all` only when followed by DO. Everywhere else they are
     ordinary identifiers, so they can be function names, parameters and calls
     (March calls always use parens, so a STRING can never follow an identifier
     here except in the DSL). We demote them before the rest of the filter runs,
     using a one-token lookahead that preserves lexbuf positions so spans stay
     correct. *)
  (* Where the lexer itself stopped.  Everything below reads ahead and then
     puts an older token's positions back in the lexbuf, and ocamllex takes
     the line, line start and offset of a new token from [lex_curr_p].  So
     the lexer's own position goes back in before each real read; without
     that, the `(` of `on loop(x)` starts where `on` ended. *)
  let base_lexer =
    let orig = base_lexer in
    let lexer_at = ref None in
    fun lexbuf ->
      Option.iter (fun p -> lexbuf.Lexing.lex_curr_p <- p) !lexer_at;
      let tok = orig lexbuf in
      lexer_at := Some lexbuf.Lexing.lex_curr_p;
      tok
  in
  let base_lexer =
    let orig = base_lexer in
    let pending : (Parser.token * Lexing.position * Lexing.position) option ref =
      ref None in
    (* The two tokens most recently handed on, for the soft keywords below
       whose keyword use is also told apart by what comes BEFORE them. *)
    let prev1 = ref Parser.EOF and prev2 = ref Parser.EOF in
    let step lexbuf =
      let (tok, sp, cp) =
        match !pending with
        | Some saved -> pending := None; saved
        | None ->
          let t = orig lexbuf in
          (t, lexbuf.Lexing.lex_start_p, lexbuf.Lexing.lex_curr_p)
      in
      let restore () =
        lexbuf.Lexing.lex_start_p <- sp;
        lexbuf.Lexing.lex_curr_p <- cp
      in
      let demote ident ~keep_when =
        let nxt = orig lexbuf in
        pending := Some (nxt, lexbuf.Lexing.lex_start_p, lexbuf.Lexing.lex_curr_p);
        restore ();
        if keep_when nxt then tok else Parser.LOWER_IDENT ident
      in
      let after_cond_head () =
        match !prev1 with Parser.IF | Parser.MATCH -> true | _ -> false in
      let after_string = function Parser.STRING _ -> true | _ -> false in
      let after_do = function Parser.DO -> true | _ -> false in
      (* `restart` is a SOFT keyword: it only introduces a supervise-child
         restart modifier when the very next token is one of the three policy
         words. Everywhere else it demotes back to an ordinary identifier.

         This is not hypothetical tidiness — stdlib/dist_supervisor.march names
         a record field and a function parameter `restart` (:31, :54, :55), in
         the module that models restart policy. Reserving the word outright
         broke that file's parse, and if our own stdlib reaches for `restart`
         as an identifier, user code will too.

         The three policy words stay hard keywords: nothing in the repo uses
         them as identifiers, and they have no lookahead signal to demote on
         (this mechanism keys off the NEXT token, not the previous one). *)
      let after_restart_type = function
        | Parser.PERMANENT | Parser.TRANSIENT | Parser.TEMPORARY -> true
        | _ -> false
      in
      (* `backoff` is a SOFT keyword on the same mechanism, and needs to be:
         the supervise block's clause is `backoff base 25 cap 5000 ...`, whose
         three labels are deliberately NOT reserved words (`cap` is the
         capability vocabulary this whole language is built on, and `base` is
         an ordinary noun). The clause is the ONLY place a lowercase word
         directly follows `backoff`, since a call writes `backoff(...)` and a
         binding writes `backoff =` — both of which demote here. *)
      let after_lower_ident = function
        | Parser.LOWER_IDENT _ -> true
        | _ -> false
      in
      (* `shutdown` likewise: `shutdown 5000` / `shutdown infinity` /
         `shutdown brutal` in a child spec, but `shutdown(pid)` — or any other
         use of the word as an identifier — demotes. Graceful shutdown ships a
         `stop` builtin whose users will reach for `shutdown` as a function
         name; reserving it would take that away for no gain. *)
      let after_shutdown_arg = function
        | Parser.INT _ | Parser.LOWER_IDENT _ -> true
        | _ -> false
      in
      (* `may` and `or` introduce a protocol's crash forms (`may crash C`,
         `A -> B : T or crash do ... end`) only when `crash` is the very next
         token; `or`/`may` as identifiers, and `or` at a line's end before a
         statement starting with `crash`, demote (NL is a token here). *)
      let after_crash = function
        | Parser.LOWER_IDENT "crash" -> true
        | _ -> false
      in
      (* `role` opens a protocol grant line (`role Ledger needs IO.FileWrite`)
         only when a role NAME follows directly; every use of `role` as an
         identifier is followed by something else (`=`, `.`, `)`, `,`, `:`,
         NL), so it demotes.  Session code names variables `role` all over
         (stdlib/session_node.march), which is why the word cannot be hard. *)
      let after_upper_ident = function
        | Parser.UPPER_IDENT _ -> true
        | _ -> false
      in
      (* `init` followed by `(` is the parameterised actor init
         (`init(env : T) { ... }`, D24), a distinct token so the grammar can
         tell it from a bare `init` expression without an LR(1) conflict; see
         parser.mly's [actor_init].  Same one-token lookahead, opposite
         direction: this PROMOTES rather than demotes. *)
      let promote_init () =
        let nxt = orig lexbuf in
        pending := Some (nxt, lexbuf.Lexing.lex_start_p, lexbuf.Lexing.lex_curr_p);
        restore ();
        match nxt with
        | Parser.LPAREN -> Parser.INIT_PAREN
        | _ -> Parser.INIT
      in
      (* `module` and `elif`/`elsif` (D4, diagnostics plan §8) are NOT
         keywords: stdlib/logger.march names a parameter `module`, and
         reserving a word has broken the stdlib before (`restart`, above).
         The same one-token lookahead promotes them to a token the grammar
         has an error production for, only in the position the slip is
         written: `module` directly before an upper-case name, and `elif`
         directly before a token that can start its condition but can never
         follow an identifier in an expression (a name, a literal, `!`):
         March calls take parentheses, so `elif n` is never a value use,
         while `elif + 1`, `elif = …`, `elif(…)` and `elif` at a line end
         all stay identifiers. *)
      let promote_to kw ~when_ =
        let nxt = orig lexbuf in
        pending := Some (nxt, lexbuf.Lexing.lex_start_p, lexbuf.Lexing.lex_curr_p);
        restore ();
        if when_ nxt then kw else tok
      in
      let starts_condition = function
        | Parser.LOWER_IDENT _ | Parser.UPPER_IDENT _ | Parser.INT _
        | Parser.FLOAT _ | Parser.STRING _ | Parser.BOOL _ | Parser.ATOM _
        | Parser.BANG -> true
        | _ -> false
      in
      match tok with
      (* Proof hints (specs/lang/lemmas.md): `calc` and `reveal` are keywords
         only where the statement is written, `calc do` and `reveal f`.  A
         call (`calc(…)`), a binding (`let reveal = …`) or a declaration
         (`fn calc()`) keeps the word an ordinary name. *)
      | Parser.LOWER_IDENT "forall" ->
        promote_to Parser.FORALL ~when_:(function Parser.LOWER_IDENT _ -> true | _ -> false)
      | Parser.LOWER_IDENT "exists" ->
        promote_to Parser.EXISTS ~when_:(function Parser.LOWER_IDENT _ -> true | _ -> false)
      (* Ghost code: `ghost` is a keyword only before `let`, `fn`/`pfn` or a
         parameter name (`ghost s : Set(Int)`).  A name is never followed by
         another name in an expression (calls take parentheses), so
         `let ghost = …`, `ghost(…)` and `fn ghost()` keep the ordinary name. *)
      | Parser.LOWER_IDENT "ghost" ->
        promote_to Parser.GHOST ~when_:(function
          | Parser.LET | Parser.FN | Parser.PFN | Parser.LOWER_IDENT _ -> true
          | _ -> false)
      (* Two-state specs: `on Msg(…) ensures P do`.  `ensures` is a keyword
         only before a token that can start its predicate but never follows a
         name in an expression (calls take parentheses), so `ensures` stays
         an ordinary name everywhere else. *)
      | Parser.LOWER_IDENT "ensures" ->
        promote_to Parser.ENSURES ~when_:(function
          | Parser.STATE -> true (* `ensures state.balance …` *)
          | t -> starts_condition t)
      | Parser.LOWER_IDENT "calc" ->
        promote_to Parser.CALC ~when_:(function Parser.DO -> true | _ -> false)
      | Parser.LOWER_IDENT "reveal" ->
        promote_to Parser.REVEAL ~when_:(function Parser.LOWER_IDENT _ | Parser.UPPER_IDENT _ -> true | _ -> false)
      | Parser.LOWER_IDENT "module" ->
        promote_to Parser.MODULE_KW ~when_:after_upper_ident
      (* `scoped` marks the handle a callback receives, in a type only:
         `f : scoped File.Handle -> r` (ocap phase 8b).  A type name follows it
         directly there, and a name is never followed by an upper-case name on
         the same line anywhere else (NL is a token here), so `scoped` stays
         an ordinary name: stdlib/authority.march has a parameter called it.
         `scoped affine H` / `scoped linear H` too: those are keywords, which
         no name is followed by on one line either. *)
      | Parser.LOWER_IDENT "scoped" ->
        promote_to Parser.SCOPED ~when_:(function
          | Parser.UPPER_IDENT _ | Parser.AFFINE | Parser.LINEAR -> true
          | _ -> false)
      | Parser.LOWER_IDENT ("elif" | "elsif") ->
        promote_to Parser.ELIF ~when_:starts_condition
      (* `not` is an ordinary function name (`not(x)`, a user's own `fn not`),
         but `not p(n)`, with an operand directly after it, means `!p(n)`.
         Left alone it was two block statements, a discarded `not` and the
         value `p(n)`, so `else not p(n) end` silently returned `p(n)`
         (specs/progress/2026-10-29-not-at-block-start-parses-as-two-statements.md).
         Same test as `elif`: a name, a literal or `!` can never follow an
         identifier in an expression, while `not(…)`, `fn not(`, `not,`,
         `not)` and `not` at a line end keep the name.  [Parser.BANG] builds
         the same `EApp (EVar "not", …)` a call does, so a user-defined
         `not` still shadows it. *)
      | Parser.LOWER_IDENT "not" ->
        promote_to Parser.BANG ~when_:starts_condition
      | Parser.ROLE      -> demote "role"      ~keep_when:after_upper_ident
      | Parser.INIT      -> promote_init ()
      | Parser.MAY       -> demote "may"       ~keep_when:after_crash
      | Parser.ORWORD    -> demote "or"        ~keep_when:after_crash
      | Parser.TEST      -> demote "test"      ~keep_when:after_string
      | Parser.DESCRIBE  -> demote "describe"  ~keep_when:after_string
      | Parser.SETUP     -> demote "setup"     ~keep_when:after_do
      | Parser.SETUP_ALL -> demote "setup_all" ~keep_when:after_do
      | Parser.RESTART   -> demote "restart"   ~keep_when:after_restart_type
      | Parser.BACKOFF   -> demote "backoff"   ~keep_when:after_lower_ident
      | Parser.SHUTDOWN  -> demote "shutdown"  ~keep_when:after_shutdown_arg
      (* `on`, `loop`, `by` and `opaque` are keywords only where they are
         written as one; everywhere else they are ordinary names, so a
         parameter `on`, a function `loop`, a pattern variable `by` or a
         `let opaque = …` parse (Strata GAPS S1/S2/S4/S7).
         - `on Msg(…)`: an actor handler. A name is never followed by an
           upper-case name in an expression (calls take parentheses).
         - `loop do` / `loop label do`: a protocol loop.
         - `choose by Chooser:`, `assert P by lemma(…)`, `assert P by do`:
           a proof hint is one lemma call or a `do` block (lemmas.md), so a
           name or `do` follows.  `by(…)` is therefore a call.
         - `opaque type T` and the `@[opaque]` attribute.
         `if loop do …` / `match by do …` put the NAME before `do`, so after
         `if`/`match` both stay names. *)
      | Parser.ON        -> demote "on"        ~keep_when:after_upper_ident
      | Parser.LOOP      -> demote "loop"      ~keep_when:(function
          | (Parser.DO | Parser.LOWER_IDENT _) -> not (after_cond_head ())
          | _ -> false)
      | Parser.BY        -> demote "by"        ~keep_when:(function
          | Parser.LOWER_IDENT _ | Parser.UPPER_IDENT _ -> true
          | Parser.DO -> not (after_cond_head ())
          | _ -> false)
      | Parser.OPAQUE    -> demote "opaque"    ~keep_when:(function
          | Parser.TYPE -> true
          | Parser.RBRACKET -> !prev1 = Parser.LBRACKET && !prev2 = Parser.AT
          | _ -> false)
      | _ -> restore (); tok
    in
    fun lexbuf ->
      let t = step lexbuf in
      prev2 := !prev1;
      prev1 := t;
      t
  in
  let stack : context Stack.t = Stack.create () in
  let pending_match_depths : int Stack.t = Stack.create () in
  (* Parallel to pending_match_depths: whether each pending MATCH is a cond
     form (`match do`, no scrutinee). Pushed at MATCH, popped by the matching
     DO in lockstep with pending_match_depths so they stay aligned. *)
  let pending_match_conds : bool Stack.t = Stack.create () in
  (* Paren-depths at which a monadic `with` is awaiting its opening [DO], so
     that [DO] pushes a [With] context rather than a plain [Block]. Recorded on
     the [<-] (GETS) token, which appears only in with-bindings. *)
  let pending_with_depths : int Stack.t = Stack.create () in
  let paren_depth = ref 0 in
  (* Tokens read ahead and not yet handed on, next one first, each with its
     original lexbuf positions so that a re-read token restores the correct
     span information.

     It is a list and not a queue because a token is put back at the FRONT:
     the token just read is the next one to read.  It used to be a FIFO queue
     that only pushed at the end, which is the same thing only while it is
     empty.  With tokens of an arm lookahead still queued, a `match` or a
     continuation line put its token back BEHIND them, and the parser got
     `foo ( match do y` for `foo(match y do`
     (specs/progress/2026-12-25-token-filter-requeue-reorders-tokens.md). *)
  let buffer : tok_with_pos list ref = ref [] in
  (* Stack of match states, one per nested match level *)
  let match_states : match_state Stack.t = Stack.create () in

  (* Curried-call juxtaposition guard (grammar §7.3).
     March functions are uncurried, so `f(1)(2)` is not a chained call; the
     old parser silently split it into two statements and DISCARDED `(2)`.
     We reject it as a newline-sensitive parse error instead, while still
     accepting an IIFE `(fn x -> x)(5)` (the `)` closes a GROUP, not a call)
     and a two-line `f(1)⏎(g(2))` (the newline signals two statements).

     [paren_kinds] classifies each emitted [LPAREN]: [true] = a CALL's arg
     list (the preceding significant token is value-ending), [false] = a
     grouping/tuple/lambda paren. Popped on the matching [RPAREN].
     [last_closed_call] records whether the most-recently-closed paren was a
     call, so the guard can tell `f(1)(` (reject) from `(expr)(` (allow).
     [prev_significant] is the last non-NL token emitted to the parser;
     [saw_nl_since_significant] is set whenever an NL passes through the
     stream (even one that is later swallowed) and cleared on any non-NL
     token — this is the ONLY place the newline survives, since the parser
     never sees these NLs. *)
  let paren_kinds : bool Stack.t = Stack.create () in
  let last_closed_call = ref false in
  let prev_significant : Parser.token option ref = ref None in
  let saw_nl_since_significant = ref false in
  let is_value_ending = function
    | Parser.LOWER_IDENT _ | Parser.UPPER_IDENT _
    | Parser.RPAREN | Parser.RBRACKET -> true
    | _ -> false
  in
  (* Can this token END an expression?  A superset of [is_value_ending],
     which stays as-is because it also decides whether a paren is a CALL's
     arg list for the curried-call guard — a literal never opens one, so
     `1(` must keep classifying as a group there.

     The statement decision needs the wider notion: the grammar's call rule
     takes an [expr_field], which a LITERAL also reduces to, so `let _ = 1`
     ⏎ `()` was still glued into `1()`. Interpreted that raised "applied
     non-function value: 1"; compiled it reached codegen as a call to a
     literal and emitted invalid IR — `declare ptr @<lit>()` — which clang
     rejected with "expected function name".

     The same holds for the closing token of every other [expr_atom] (#1179):
     `}` (a record literal or update), `end` (a `do ... end` block) and the
     end of an interpolated string. Without them `let r = { x: 1 }` ⏎
     `(r.x + 1)` was glued into `{ x: 1 }(r.x + 1)`, and `let g = do ... end`
     ⏎ `("x")` silently CALLED `g`. Every other `end` (of an `if`, `match`,
     local `fn`, `mod`, ...) and `}` (a record type or pattern) already ended
     a statement, or is followed by a keyword rather than a `(`; at those
     sites the retag is a no-op, because [LPAREN_STMT] is accepted wherever
     a statement or a match-arm pattern can start. *)
  let ends_expression = function
    | Parser.INT _ | Parser.FLOAT _ | Parser.STRING _
    | Parser.BOOL _ | Parser.ATOM _
    | Parser.RBRACE | Parser.END | Parser.INTERP_END _ -> true
    | t -> is_value_ending t
  in

  let in_match () =
    not (Stack.is_empty stack) && Stack.top stack = Match
  in

  let cur_ms () =
    if Stack.is_empty match_states then None
    else Some (Stack.top match_states)
  in

  (* Read the next token, restoring lexbuf positions if the token
     comes from the lookahead buffer. *)
  let raw lexbuf =
    match !buffer with
    | { tok; start_p; curr_p } :: rest ->
      buffer := rest;
      lexbuf.Lexing.lex_start_p <- start_p;
      lexbuf.Lexing.lex_curr_p  <- curr_p;
      tok
    | [] -> base_lexer lexbuf
  in

  (* Put the token just read back at the front of the buffer, saving the
     current lexbuf positions so they can be restored when it is read again. *)
  let push_buf tok lexbuf =
    buffer := {
      tok;
      start_p = lexbuf.Lexing.lex_start_p;
      curr_p  = lexbuf.Lexing.lex_curr_p;
    } :: !buffer
  in

  (* Peek one token and re-queue it, leaving the lexbuf positions on the
     token being returned. Menhir reads $startpos/$endpos of a token from the
     lexbuf after the lexer returns it, so a bare [raw]+[push_buf] would give
     that token the PEEKED token's position: every `match x do ... end` span
     then started at `x`, and a fix that wraps the whole expression
     (`Authority.ignore(...)`) was spliced in after the `match` keyword. *)
  let peek_keeping_pos lexbuf =
    let start_p = lexbuf.Lexing.lex_start_p and curr_p = lexbuf.Lexing.lex_curr_p in
    let peeked = raw lexbuf in
    push_buf peeked lexbuf;
    lexbuf.Lexing.lex_start_p <- start_p;
    lexbuf.Lexing.lex_curr_p <- curr_p;
    peeked
  in

  (* Check if a token could start a match arm pattern.

     Kept in sync with the grammar's `pattern` / `simple_pattern` rules
     (parser.mly): `pattern` accepts qualified_upper (UPPER_IDENT), ATOM,
     and simple_pattern; `simple_pattern` accepts UNDERSCORE,
     soft_lower_name (LOWER_IDENT plus the soft keywords below), INT,
     MINUS INT, FLOAT, MINUS FLOAT, STRING, BOOL, LPAREN, LBRACKET, and
     LBRACE (record pattern `{ x, y: p }`).
     There is no CHAR token in this grammar. *)
  let is_pattern_start tok =
    match tok with
    | Parser.UPPER_IDENT _ | Parser.LOWER_IDENT _
    | Parser.UNDERSCORE | Parser.INT _ | Parser.FLOAT _ | Parser.STRING _
    | Parser.BOOL _
    | Parser.LPAREN | Parser.LBRACKET | Parser.LBRACE | Parser.MINUS
    | Parser.ATOM _
    (* soft_lower_name keywords also usable as a var-pattern binder *)
    | Parser.STATE | Parser.INIT | Parser.INIT_PAREN | Parser.LOOP | Parser.ON
    | Parser.PROTOCOL | Parser.APP | Parser.AS | Parser.WITH
    | Parser.WHEN | Parser.USE | Parser.IN | Parser.FOR
    | Parser.TAG -> true
    | _ -> false
  in

  (* Scan ahead to determine if the upcoming tokens form a new arm
     (pattern ... ARROW) or are a continuation of the current arm body.

     first_tok is the first token already consumed from the stream.
     Strategy: process first_tok then read more tokens until we see
     either ARROW at depth=0 or NL at depth=0.
     If ARROW -> new arm. If NL -> body continuation.
     Also bail on tokens that can't appear in patterns at depth=0.

     [is_cond] is true when the enclosing match is the cond form
     (`match do BoolExpr -> body end`), where the thing before `->` is a full
     boolean expression rather than a plain pattern. In that mode — and, for a
     scrutinee match, once a WHEN token has been seen (we are now scanning the
     guard expression of `Pattern when GuardExpr -> body`) — the binary
     operators below are legitimate parts of the expression, NOT a signal that
     this is a body continuation, so we must keep scanning toward the ARROW
     instead of bailing. The structural bail-outs (EQUALS/DO/LET/IF/MATCH/FN/
     PFN/ASSERT) stay unconditional: those only ever appear in a body
     continuation, and they guard against a spurious depth-0 ARROW from a
     nested lambda/construct being mistaken for an arm separator.

     [is_choose] is true inside a protocol `choose by R: ... end`, whose arms
     are exactly `label -> ...`. There a depth-0 COLON before any ARROW means
     the line is a LABELLED message step (`tick: A -> B : T`) continuing the
     current branch, never a new arm (2026-09-23). *)
  let lookahead_is_new_arm ~is_cond ~is_choose first_tok lexbuf =
    let buffered_tokens : tok_with_pos Queue.t = Queue.create () in
    (* first_tok was just returned by raw lexbuf, so current positions are its *)
    Queue.push {
      tok     = first_tok;
      start_p = lexbuf.Lexing.lex_start_p;
      curr_p  = lexbuf.Lexing.lex_curr_p;
    } buffered_tokens;
    let depth = ref 0 in
    let result = ref false in
    let done_ = ref false in
    (* Set once a depth-0 WHEN is seen: everything after it up to the ARROW is
       guard-expression territory, so suppress the operator bail-out just like
       cond mode does. *)
    let seen_when = ref false in

    let process tok =
      (* Binary operators are only a bail-out signal outside boolean-expression
         territory (i.e. not a cond arm and not past a guard's WHEN). *)
      let suppress_operators = is_cond || !seen_when in
      match tok with
      | Parser.ARROW when !depth = 0 ->
        result := true;
        done_ := true
      | Parser.NL when !depth = 0 ->
        result := false;
        done_ := true
      | Parser.EOF ->
        result := false;
        done_ := true
      | Parser.END when !depth = 0 ->
        result := false;
        done_ := true
      | Parser.LPAREN | Parser.LBRACKET | Parser.LBRACE ->
        incr depth
      | Parser.RPAREN | Parser.RBRACKET | Parser.RBRACE ->
        if !depth > 0 then decr depth
        else begin
          result := false;
          done_ := true
        end
      | Parser.COLON when !depth = 0 && is_choose ->
        result := false;
        done_ := true
      | Parser.WHEN when !depth = 0 ->
        (* Entering a match arm's guard expression. *)
        seen_when := true
      | Parser.EQUALS | Parser.DO | Parser.LET | Parser.IF
      | Parser.MATCH | Parser.FN | Parser.PFN | Parser.ASSERT
        when !depth = 0 ->
        result := false;
        done_ := true
      | Parser.PLUS | Parser.STAR | Parser.SLASH | Parser.PERCENT
      | Parser.PIPE_ARROW | Parser.LEQ | Parser.GEQ | Parser.EQEQ
      | Parser.NEQ | Parser.AND | Parser.OR | Parser.PLUSPLUS
        when !depth = 0 && not suppress_operators ->
        result := false;
        done_ := true
      | _ -> ()
    in

    (* Process the first token *)
    process first_tok;

    (* Continue reading if not done — save positions for each new token.
       [raw] takes the tokens already read ahead first, in order, and only
       then asks the lexer; reading the lexer directly would scan PAST the
       buffered tokens and then queue the new ones behind them. *)
    while not !done_ do
      let tok = raw lexbuf in
      Queue.push {
        tok;
        start_p = lexbuf.Lexing.lex_start_p;
        curr_p  = lexbuf.Lexing.lex_curr_p;
      } buffered_tokens;
      process tok
    done;
    (* Put the scanned tokens back in front of whatever is still buffered *)
    buffer := List.of_seq (Queue.to_seq buffered_tokens) @ !buffer;
    !result
  in

  (* If suppress_nl is active and we see a non-NL token, transition to in_arm_body.
     Must be called before token-specific dispatch for tokens that have
     their own handlers (DO, MATCH, LPAREN, etc.) *)
  let check_arm_body_transition tok =
    match tok with
    | Parser.NL -> ()  (* NL is handled separately *)
    | _ ->
      (match cur_ms () with
       | Some ms when ms.ms_suppress_nl ->
         ms.ms_suppress_nl <- false;
         ms.ms_in_arm_body <- true
       | _ -> ())
  in

  let rec next lexbuf =
    let tok = raw lexbuf in
    dispatch tok lexbuf

  and dispatch tok lexbuf =
    (* Record every newline that passes through the emit stream — even ones
       swallowed below — so the LPAREN guard in [emit] can tell `f(1)(2)`
       (reject) from `f(1)⏎(g(2))` (two statements, allow). *)
    (match tok with Parser.NL -> saw_nl_since_significant := true | _ -> ());
    check_arm_body_transition tok;
    match tok with
    | Parser.MATCH ->
      Stack.push !paren_depth pending_match_depths;
      (* Cond form iff DO immediately follows the `match` keyword (`match do`,
         no scrutinee). Peek exactly one token and re-queue it so dispatch
         proceeds unchanged — re-queuing whatever we saw (including an NL)
         leaves the downstream NL handling byte-for-byte as before. The
         idiomatic cond form always writes `match do` on one line, so no NL
         ever sits between the keyword and DO here. *)
      let peeked = peek_keeping_pos lexbuf in
      Stack.push (peeked = Parser.DO) pending_match_conds;
      tok

    (* `<-` (GETS) appears only in monadic with-bindings. Record the with's
       paren-depth so the following [DO] opens a [With] block whose [else]
       arms are newline-separated. Multiple bindings of one `with` share a
       paren-depth; dedup them to a single pending entry so exactly one [DO]
       consumes it. *)
    | Parser.GETS ->
      if Stack.is_empty pending_with_depths
         || Stack.top pending_with_depths <> !paren_depth
      then Stack.push !paren_depth pending_with_depths;
      tok

    (* CHOOSE BY chooser: ... END has END without DO — peek ahead
       for BY to distinguish from Chan.choose(...) expressions. *)
    | Parser.CHOOSE ->
      let next_tok = peek_keeping_pos lexbuf in
      (match next_tok with
       | Parser.BY ->
         (* Protocol choose block — push Match so NL works as branch separator *)
         Stack.push Match stack;
         Stack.push { ms_suppress_nl = false; ms_in_arm_body = false; ms_is_choose = true; ms_is_cond = false } match_states;
         tok
       | _ -> tok)

    | Parser.DO ->
      if not (Stack.is_empty pending_match_depths)
         && Stack.top pending_match_depths = !paren_depth
      then begin
        ignore (Stack.pop pending_match_depths);
        (* pending_match_conds is pushed for every MATCH and popped here in
           lockstep, so it is non-empty whenever pending_match_depths matched. *)
        let is_cond =
          if Stack.is_empty pending_match_conds then false
          else Stack.pop pending_match_conds
        in
        Stack.push Match stack;
        Stack.push { ms_suppress_nl = false; ms_in_arm_body = false; ms_is_choose = false; ms_is_cond = is_cond } match_states
      end
      else if not (Stack.is_empty pending_with_depths)
         && Stack.top pending_with_depths = !paren_depth
      then begin
        (* This is a monadic `with`'s DO. The body is block-style (like a
           plain Block); the ELSE handler promotes it to Match for the arms. *)
        ignore (Stack.pop pending_with_depths);
        Stack.push With stack
      end else
        Stack.push Block stack;
      tok

    | Parser.END ->
      if not (Stack.is_empty stack) then begin
        let ctx = Stack.pop stack in
        if ctx = Match && not (Stack.is_empty match_states) then
          ignore (Stack.pop match_states)
      end;
      tok

    | Parser.LPAREN | Parser.LBRACKET | Parser.LBRACE ->
      incr paren_depth;
      Stack.push Paren stack;
      tok

    | Parser.RPAREN | Parser.RBRACKET | Parser.RBRACE ->
      decr paren_depth;
      if not (Stack.is_empty stack) then ignore (Stack.pop stack);
      tok

    | Parser.ARROW when in_match () ->
      (* After -> in a match body, suppress all NLs until a real token *)
      (match cur_ms () with
       | Some ms ->
         ms.ms_suppress_nl <- true;
         ms.ms_in_arm_body <- false
       | None -> ());
      tok

    | Parser.ELSE
      when (not (Stack.is_empty stack)) && Stack.top stack = With ->
      (* Entering the else-arms of a monadic `with`. Promote the With block to
         a Match context so newlines separate the arms exactly like a `match`
         body; the single matching END pops this Match context. The arms are
         ordinary pattern arms (not the cond form), so ms_is_cond = false. *)
      ignore (Stack.pop stack);
      Stack.push Match stack;
      Stack.push { ms_suppress_nl = false; ms_in_arm_body = false; ms_is_choose = false; ms_is_cond = false } match_states;
      tok

    | Parser.NL ->
      if in_match () then begin
        match cur_ms () with
        | Some ms when ms.ms_suppress_nl ->
          (* Still eating NLs after ARROW — skip *)
          next lexbuf
        | Some ms when ms.ms_in_arm_body ->
          (* Inside an arm body: peek ahead to decide if this NL
             separates arms or continues the current arm body. *)
          let rec skip_nls lexbuf =
            let t = raw lexbuf in
            match t with
            | Parser.NL -> skip_nls lexbuf
            | other -> other
          in
          let after = skip_nls lexbuf in
          (match after with
          | Parser.END ->
            (* NL before END — suppress, dispatch END *)
            ms.ms_in_arm_body <- false;
            dispatch after lexbuf
          | Parser.PIPE ->
            (* Explicit pipe arm separator, on its own line (`\n  | pat -> ...`):
               the NL and PIPE together are ONE logical arm boundary, so the
               PIPE itself becomes the (single) arm_sep token delivered to the
               parser — it must NOT also be re-queued, or the parser sees a
               second, unconsumed PIPE right after this NL/PIPE arm_sep and
               gets stuck (`branch` has no production for a leading PIPE). *)
            ms.ms_in_arm_body <- false;
            Parser.PIPE
          | Parser.UPPER_IDENT _ as tok_after when ms.ms_is_choose ->
            (* A protocol step (`A -> B : T`) continuing this choose branch:
               its ARROW is not an arm's. *)
            push_buf tok_after lexbuf;
            next lexbuf
          | tok_after when is_pattern_start tok_after ->
            (* Could be a new arm or a body continuation.
               Use lookahead: pass tok_after as the first token, then
               scan for ARROW vs NL *)
            if lookahead_is_new_arm ~is_cond:ms.ms_is_cond
                 ~is_choose:ms.ms_is_choose tok_after lexbuf then begin
              (* New arm — emit NL as arm separator *)
              ms.ms_in_arm_body <- false;
              Parser.NL
            end else begin
              (* Body continuation — suppress NL *)
              next lexbuf
            end
          | other ->
            (* Not a pattern start — body continuation, suppress NL *)
            push_buf other lexbuf;
            next lexbuf)
        | _ ->
          (* Not in arm body (before first arm or no match state).
             Collapse NLs and peek for END. *)
          let rec skip_nls lexbuf =
            let t = raw lexbuf in
            match t with
            | Parser.NL -> skip_nls lexbuf
            | other -> other
          in
          let after = skip_nls lexbuf in
          (match after with
          | Parser.END ->
            dispatch after lexbuf
          | Parser.PIPE ->
            (* Leading pipe before the very first arm, on its own line
               (`match x do\n  | pat -> ...`): same fix as the in-arm-body
               PIPE case above — the PIPE is the arm_sep, not a token to
               re-queue after a separately-emitted NL. *)
            Parser.PIPE
          | other ->
            push_buf other lexbuf;
            Parser.NL)
      end else
        next lexbuf  (* outside match body — swallow *)

    | _ ->
      tok
  in

  (* Single outermost boundary for the curried-call guard. [next] produces the
     token actually handed to the parser; here — and ONLY here, so swallowed
     NLs and lookahead re-queues can never double-count — we maintain the
     paren-kind stack, remember the previous significant token, and reject a
     [LPAREN] that immediately follows a call's closing [RPAREN] with no
     intervening newline. *)
  let emit lexbuf =
    let tok = next lexbuf in
    let tok =
      match tok with
      | Parser.LPAREN ->
        (* Guard: `<call>)( ...` on one line is a curried-call juxtaposition. *)
        if !prev_significant = Some Parser.RPAREN
           && not !saw_nl_since_significant
           && !last_closed_call
        then
          raise (March_errors.Errors.ParseError
            ("`f(...)(...)` is not a chained call — March functions are not \
              curried.",
             Some "Write `f(a, b)` for a multi-argument call, or put the second \
                   call on its own line if you meant two separate statements.",
             lexbuf.Lexing.lex_start_p));
        (* Classify this paren: a CALL's arg list (`f(`/`Con(`/`g()(`/`xs[i](`)
           iff the preceding significant token is value-ending AND on the SAME
           LINE; otherwise a group/tuple/unit. [prev_significant] still holds
           the token before this LPAREN — it is not updated until the bottom of
           [emit].

           The same-line requirement is what makes a `(`-led line its own
           statement (grammar §7.3 — `f(1)⏎(g(2))` is two statements). Inside a
           block the NL is swallowed, so without the retag below the parser saw
           the two adjacent and applied the call rule: `let _ = a`⏎`()` parsed
           as `let _ = a()`, silently INVOKING the parameter — a
           control-transfer crash once compiled. [LPAREN_STMT] is accepted only
           by the group/tuple/unit rules (and, for a match arm opening on a
           fresh line, the pattern rules), never by the call rule. *)
        let value_ending_prev =
          match !prev_significant with
          | Some t -> is_value_ending t
          | None -> false
        in
        (* Statement decision uses the wider [ends_expression] (literals
           included — see its comment); the paren-kind push below keeps the
           narrower [is_value_ending] so the curried-call guard is unchanged. *)
        let expr_ending_prev =
          match !prev_significant with
          | Some t -> ends_expression t
          | None -> false
        in
        let starts_statement = expr_ending_prev && !saw_nl_since_significant in
        Stack.push (value_ending_prev && not starts_statement) paren_kinds;
        if starts_statement then Parser.LPAREN_STMT else tok
      | Parser.RPAREN ->
        last_closed_call :=
          (if Stack.is_empty paren_kinds then false else Stack.pop paren_kinds);
        tok
      | _ -> tok
    in
    (match tok with
     | Parser.NL -> ()  (* keep saw_nl set; prev_significant unchanged *)
     | _ ->
       prev_significant := Some tok;
       saw_nl_since_significant := false);
    tok
  in
  emit

(* ── Open-construct tracking (diagnostics plan §5, D1) ─────────────────────

   [make_with_state] wraps [make] and watches the FILTERED token stream (what
   the parser actually sees) to keep a stack of the constructs currently open,
   each with the position of the keyword that opened it. [Parse] reads it only
   after a parse has failed, to point a structural error ("missing `end`") at
   the construct that is missing it instead of at the token where the grammar
   gave up, which by construction is after the mistake.

   - An opening keyword (IF, FN, MATCH, MOD, WITH, ...) is held in a PENDING
     register keyed by paren depth, the way [pending_match_depths] is above;
     the next [DO] at that depth consumes it and pushes an opener named after
     it. [ARROW] at that depth clears it: an arrow-form lambda `fn x -> body`
     (parser.mly, [lambda]) and a match arm never get a [DO]. A [DO] with
     nothing pending pushes a bare "do" opener.
   - `choose by R: ... end` (parser.mly:1072) is the one construct that closes
     with [END] without a [DO]; it is pushed at its [BY].
   - [END] pops the innermost opener and records the pair; an [END] with
     nothing open is remembered as stray.
   - [ELSE] marks the innermost opener when it is an `if` ([saw_else]); an
     [IF] directly after that [ELSE] marks it as heading an `else if` chain.
   The state is advisory: [Parse] applies it to a diagnostic's span, notes and
   fix only, never to whether a program parses. *)

type opener = {
  op_kw : string;                 (* the opening keyword, e.g. "if" *)
  op_pos : Lexing.position;       (* where that keyword starts *)
  mutable op_saw_else : bool;     (* an `if` that reached its `else` *)
  mutable op_else_if : bool;      (* ... whose else branch is another `if` *)
}

type open_state = {
  openers : opener list;          (* innermost first *)
  decls : (Lexing.position * opener list) list;
      (* every declaration keyword (fn, pfn, type, mod, ...) seen while a
         construct was open, with the openers open at that moment
         (innermost first); oldest first *)
  closed : (opener * Lexing.position) list;
      (* every opener an END closed, with that END's position, oldest first *)
  stray_end : Lexing.position option;  (* the first END that closed nothing *)
  last_tok : Parser.token option;      (* the most recent token emitted *)
  last_pos : Lexing.position;          (* ... and where it starts *)
}

let opener_keyword = function
  | Parser.IF -> Some "if" | Parser.RESTRICT -> Some "restrict" | Parser.FN -> Some "fn" | Parser.PFN -> Some "pfn"
  | Parser.MATCH -> Some "match" | Parser.MOD -> Some "mod"
  | Parser.ACTOR -> Some "actor" | Parser.APP -> Some "app"
  | Parser.WITH -> Some "with" | Parser.TEST -> Some "test"
  | Parser.DESCRIBE -> Some "describe" | Parser.SETUP -> Some "setup"
  | Parser.SETUP_ALL -> Some "setup_all" | Parser.SUPERVISE -> Some "supervise"
  | Parser.EXTERN -> Some "extern" | Parser.PROTOCOL -> Some "protocol"
  | Parser.LOOP -> Some "loop" | Parser.ON_START -> Some "on_start"
  | Parser.ON_STOP -> Some "on_stop" | Parser.SIG -> Some "sig"
  | Parser.TRANSITIONS -> Some "transitions" | Parser.INTERFACE -> Some "interface"
  | Parser.IMPL -> Some "impl"
  | _ -> None

let is_declaration_keyword = function
  | Parser.FN | Parser.PFN | Parser.MOD | Parser.TYPE | Parser.PTYPE
  | Parser.ACTOR | Parser.APP | Parser.IMPL | Parser.INTERFACE
  | Parser.PROTOCOL | Parser.EXTERN | Parser.SIG | Parser.TEST
  | Parser.DESCRIBE | Parser.NEEDS | Parser.DERIVE | Parser.SATISFY -> true
  | _ -> false

let make_with_state (base_lexer : Lexing.lexbuf -> Parser.token)
    : (Lexing.lexbuf -> Parser.token) * (unit -> open_state) =
  (* [make] peeks one raw token after MATCH and CHOOSE and re-queues it, so
     when it RETURNS those two the lexbuf already points at the token after
     them. Their own positions are captured here, below the filter, in lexing
     order (the filter never drops or reorders either). *)
  let peeked_kw : Lexing.position Queue.t = Queue.create () in
  let base lexbuf =
    let t = base_lexer lexbuf in
    (match t with
     | Parser.MATCH | Parser.CHOOSE -> Queue.add lexbuf.Lexing.lex_start_p peeked_kw
     | _ -> ());
    t
  in
  let filtered = make base in
  let decls = ref [] in
  let depth = ref 0 in
  let pending : (int, string * Lexing.position) Hashtbl.t = Hashtbl.create 8 in
  let openers : opener list ref = ref [] in
  let closed : (opener * Lexing.position) list ref = ref [] in
  let stray_end = ref None in
  let last_tok = ref None in
  let last_pos = ref Lexing.dummy_pos in
  let observe tok (pos : Lexing.position) =
    let pos =
      match tok with
      | Parser.MATCH | Parser.CHOOSE when not (Queue.is_empty peeked_kw) ->
        Queue.pop peeked_kw
      | _ -> pos
    in
    let prev = !last_tok in
    if is_declaration_keyword tok && !openers <> [] then
      decls := (pos, !openers) :: !decls;
    (match tok with
     | Parser.LPAREN | Parser.LPAREN_STMT | Parser.INIT_PAREN
     | Parser.LBRACKET | Parser.LBRACE -> incr depth
     | Parser.RPAREN | Parser.RBRACKET | Parser.RBRACE ->
       Hashtbl.remove pending !depth;
       decr depth
     | Parser.ARROW -> Hashtbl.remove pending !depth
     | Parser.DO ->
       let (kw, p) =
         match Hashtbl.find_opt pending !depth with
         | Some kp -> Hashtbl.remove pending !depth; kp
         | None -> ("do", pos)
       in
       openers := { op_kw = kw; op_pos = p; op_saw_else = false;
                    op_else_if = false } :: !openers
     | Parser.BY when prev = Some Parser.CHOOSE ->
       Hashtbl.remove pending !depth;
       openers := { op_kw = "choose"; op_pos = !last_pos; op_saw_else = false;
                    op_else_if = false } :: !openers
     | Parser.END ->
       (match !openers with
        | o :: rest -> openers := rest; closed := (o, pos) :: !closed
        | [] -> if !stray_end = None then stray_end := Some pos)
     | Parser.ELSE ->
       (match !openers with
        | o :: _ when o.op_kw = "if" -> o.op_saw_else <- true
        | _ -> ())
     | _ -> ());
    (match tok with
     | Parser.IF when prev = Some Parser.ELSE ->
       (match !openers with
        | o :: _ when o.op_kw = "if" && o.op_saw_else -> o.op_else_if <- true
        | _ -> ())
     | _ -> ());
    (match opener_keyword tok with
     | Some kw -> Hashtbl.replace pending !depth (kw, pos)
     | None -> ());
    (match tok with
     | Parser.NL -> ()
     | _ -> last_tok := Some tok; last_pos := pos)
  in
  let lexer lexbuf =
    let tok = filtered lexbuf in
    observe tok lexbuf.Lexing.lex_start_p;
    tok
  in
  let state () =
    { openers = !openers; decls = List.rev !decls;
      closed = List.rev !closed; stray_end = !stray_end;
      last_tok = !last_tok; last_pos = !last_pos }
  in
  (lexer, state)
