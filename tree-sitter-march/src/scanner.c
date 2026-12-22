#include "tree_sitter/parser.h"
#include <stdbool.h>
#include <string.h>

enum TokenType {
  BLOCK_COMMENT,
  STMT_LPAREN,
  ERROR_SENTINEL,
  STRING_CONTENT,
  PREFIX_NOT,
};

void *tree_sitter_march_external_scanner_create()   { return NULL; }
void  tree_sitter_march_external_scanner_destroy(void *p) {}
void  tree_sitter_march_external_scanner_reset(void *p) {}
unsigned tree_sitter_march_external_scanner_serialize(void *p, char *buf) { return 0; }
void tree_sitter_march_external_scanner_deserialize(void *p, const char *b, unsigned n) {}

/* Skip whitespace; report whether a newline was crossed. */
static bool skip_ws(TSLexer *lexer) {
  bool saw_newline = false;
  while (lexer->lookahead == ' ' || lexer->lookahead == '\t' ||
         lexer->lookahead == '\n' || lexer->lookahead == '\r') {
    if (lexer->lookahead == '\n') saw_newline = true;
    lexer->advance(lexer, true);
  }
  return saw_newline;
}

static bool ident_char(int32_t c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '_' || c == '\'';
}

/* `not` as the prefix operator: the compiler's token filter
   (lib/parser/token_filter.ml) promotes the name `not` to `!` when a name, a
   literal or another `!` follows on the same line.  `not(x)`, `not,`, `not)`
   and `not` at a line end stay the ordinary name.  The lexer is on the `n`. */
static bool scan_prefix_not(TSLexer *lexer) {
  for (const char *p = "not"; *p; p++) {
    if (lexer->lookahead != *p) return false;
    lexer->advance(lexer, false);
  }
  if (lexer->lookahead != ' ' && lexer->lookahead != '\t') return false;
  lexer->mark_end(lexer);
  while (lexer->lookahead == ' ' || lexer->lookahead == '\t')
    lexer->advance(lexer, false);

  int32_t c = lexer->lookahead;
  if (c == '"' || (c >= '0' && c <= '9')) return true;
  if (c == '!') {                       /* `not !x`, but not `not != x` */
    lexer->advance(lexer, false);
    return lexer->lookahead != '=';
  }
  if (c == ':') {                       /* an atom, not `not : T` */
    lexer->advance(lexer, false);
    return ident_char(lexer->lookahead);
  }
  if (!ident_char(c)) return false;

  /* A word: an operand, unless it is a keyword that can follow a complete
     expression (`match not do`). */
  char word[8];
  unsigned n = 0;
  while (ident_char(lexer->lookahead)) {
    if (n < sizeof word) word[n] = (char)lexer->lookahead;
    n++;
    lexer->advance(lexer, false);
  }
  static const char *const after_expr[] = {
    "do", "end", "else", "then", "when", "with", "in", "as", "for", "by",
  };
  if (n >= sizeof word) return true;
  word[n] = 0;
  for (unsigned i = 0; i < sizeof after_expr / sizeof *after_expr; i++)
    if (strcmp(word, after_expr[i]) == 0) return false;
  return true;
}

bool tree_sitter_march_external_scanner_scan(
    void *payload, TSLexer *lexer, const bool *valid_symbols
) {
  /* During error recovery every symbol is valid, ERROR_SENTINEL included.
     Producing STMT_LPAREN there would let recovery split a call anywhere. */
  bool recovering = valid_symbols[ERROR_SENTINEL];

  /* Inside a "..." string: its text up to a `"`, a `\` or a `${`, whitespace
     and `--` included.  Claimed here, before the lexer, which would otherwise
     skip the whitespace or lex a `--` as a comment. */
  if (valid_symbols[STRING_CONTENT] && !recovering) {
    bool has = false;
    for (;;) {
      int32_t c = lexer->lookahead;
      if (c == 0 || c == '"' || c == '\\') break;
      if (c == '$') {
        lexer->mark_end(lexer);
        lexer->advance(lexer, false);
        if (lexer->lookahead == '{') {
          if (!has) return false;
          lexer->result_symbol = STRING_CONTENT;
          return true;
        }
        has = true;
        continue;
      }
      lexer->advance(lexer, false);
      has = true;
    }
    if (!has) return false;
    lexer->mark_end(lexer);
    lexer->result_symbol = STRING_CONTENT;
    return true;
  }

  bool want_not = valid_symbols[PREFIX_NOT] && !recovering;
  if (!valid_symbols[BLOCK_COMMENT] && !want_not &&
      !(valid_symbols[STMT_LPAREN] && !recovering)) return false;
  bool saw_newline = skip_ws(lexer);

  /* The compiler's token filter retags a line-initial `(` as LPAREN_STMT:
     after a complete expression it starts a new statement or match arm (a
     tuple, a parenthesised expression, a pattern), never a call.  Only
     offered where the grammar can start one of those, so a `(` that can
     only be a call argument list stays a plain '('. */
  if (lexer->lookahead == '(') {
    if (saw_newline && valid_symbols[STMT_LPAREN] && !recovering) {
      lexer->advance(lexer, false);
      lexer->result_symbol = STMT_LPAREN;
      return true;
    }
    return false;
  }

  if (want_not && lexer->lookahead == 'n') {
    if (!scan_prefix_not(lexer)) return false;
    lexer->result_symbol = PREFIX_NOT;
    return true;
  }

  if (!valid_symbols[BLOCK_COMMENT]) return false;
  if (lexer->lookahead != '{') return false;
  lexer->advance(lexer, false);
  if (lexer->lookahead != '-') return false;
  lexer->advance(lexer, false);
  int depth = 1;
  while (depth > 0) {
    if (lexer->lookahead == 0) return false;
    if (lexer->lookahead == '{') {
      lexer->advance(lexer, false);
      if (lexer->lookahead == '-') { lexer->advance(lexer, false); depth++; }
    } else if (lexer->lookahead == '-') {
      lexer->advance(lexer, false);
      if (lexer->lookahead == '}') { lexer->advance(lexer, false); depth--; }
    } else {
      lexer->advance(lexer, false);
    }
  }
  lexer->result_symbol = BLOCK_COMMENT;
  return true;
}
