/* Contextual escapers for the ~H sigil.
 *
 * Each escaper corresponds to one parse context in
 * specs/security/html-contexts.tbl. The context is chosen at COMPILE time by
 * lib/ctxesc/automaton.ml and inlined as a constant id at the call site, so
 * nothing here ever inspects a value to decide what it is.
 *
 * JS has two escapers for the same reason CSS has two, and learning that cost
 * a real vulnerability. A hole INSIDE a JS string literal only has to be unable
 * to end that literal (MARCH_ESC_JS_STRING). A hole at an EXPRESSION position
 * has no literal around it at all and cannot be made safe as code, so
 * MARCH_ESC_JS_EXPR supplies its own quotes and renders the value as an inert
 * string. Until 2026-08-20 every script context got the string escaper, so
 * `<script>var x = ${p}</script>` executed p; see
 * specs/progress/2026-08-20-h-sigil-js-and-url-attr-xss.md.
 *
 * CSS has two escapers because a style attribute alternates between two
 * positions with different syntax: a DECLARATION list (`color:red;...`), where
 * `:` and `;` are structural, and a VALUE (`#fff`, `var(--x)`), where either
 * would let the value start a new declaration. Both permit calls to an
 * allowlisted set of functions -- rejecting `var()` outright broke real
 * templates, and a denylist of `expression(`/`url(` is not credible.
 *
 * THE IDS BELOW MUST MATCH Context.escaper_id IN lib/ctxesc/context.ml.
 * That pairing is not covered by the generated-table drift check, so
 * test/test_ctx_escape.c asserts it explicitly against a copy of the OCaml
 * ordering. A mismatch would silently apply the WRONG escaper -- the worst
 * failure this component can have.
 */
#ifndef MARCH_CTX_ESCAPE_H
#define MARCH_CTX_ESCAPE_H

#include <stddef.h>

#define MARCH_ESC_HTML          0
#define MARCH_ESC_ATTR          1
#define MARCH_ESC_URL_COMPONENT 2
#define MARCH_ESC_URL_WHOLE     3
#define MARCH_ESC_CSS_VALUE     4
#define MARCH_ESC_JS_STRING     5
#define MARCH_ESC_NONE          6
#define MARCH_ESC_CSS_DECL      7
#define MARCH_ESC_CSS_URL       8
#define MARCH_ESC_JS_EXPR       9
#define MARCH_ESC_URL_PATH      10
/* MARCH_ESC_CSS_URL inside a style ATTRIBUTE: `&` is written `&amp;`, because
 * the browser decodes the attribute's character references before it parses
 * the CSS (`x&#41;;position:fixed` closed the url( until 2027-01-01). */
#define MARCH_ESC_CSS_URL_ATTR  11
#define MARCH_ESC__COUNT        12

/* What a URL that failed the scheme allowlist is replaced with. Chosen to be
 * inert in every context: it navigates nowhere and executes nothing. */
#define MARCH_URL_UNSAFE_REPLACEMENT "about:invalid#zSoyz"

/* What a URL PATH hole whose value is nothing but dots is replaced with. Such
 * a value is a dot segment (`/users/${id}/edit` with id = `..` resolves to
 * `/edit`), and no percent-encoding prevents that -- the URL parser reads
 * `%2e` as `.`. MARCH_ESC_URL_PATH only. */
#define MARCH_URL_DOT_SEGMENT_REPLACEMENT "zSoyz"

/* Escape [src, src+len) under [escaper_id], writing to [out].
 *
 * Two-pass by design: pass out=NULL to MEASURE (returns the byte count the
 * caller must allocate), then call again with a buffer of at least that size.
 * No allocation happens here, which is what lets the unit test link this file
 * on its own without the rest of the runtime.
 *
 * Returns the number of bytes written (or needed). Does NOT NUL-terminate.
 * An unknown escaper_id aborts rather than passing the value through: a bad id
 * means the emitter and the runtime disagree, and emitting unescaped output
 * would be the wrong way to fail. */
size_t march_ctx_escape(int escaper_id, const char *src, size_t len, char *out);

/* Nonzero when a whole-URL hole's value may be used as is (escaped as an
 * attribute): its scheme, if any, is on the allowlist.  MARCH_ESC_URL_WHOLE
 * is exactly this check followed by the attribute escape. */
int march_url_whole_allowed(const char *src, size_t len);
/* Percent-encode src[0..len) as a URL component (RFC 3986 unreserved bytes
 * kept, every other byte as %XX).  out must hold 3*len.  Returns bytes
 * written. */
size_t march_url_component_write(char *out, const char *src, size_t len);

/* The HTML and attribute escapers (ids MARCH_ESC_HTML / MARCH_ESC_ATTR), split
 * into their two passes so a caller can size a whole template before writing
 * it. [attr] is 0 for element content, 1 for an attribute value (which also
 * escapes the backtick). Same output as march_ctx_escape with that id.
 *
 * march_html_escape_extra: how many bytes escaping ADDS to [len] -- 0 means
 * the input needs no escaping and can be used as is.
 * march_html_escape_write: writes the escaped bytes to [out] and returns the
 * byte count; [out] must hold len + march_html_escape_extra(...) bytes. */
size_t march_html_escape_extra(const char *src, size_t len, int attr);
size_t march_html_escape_write(char *out, const char *src, size_t len, int attr);
/* march_html_escape_write when the caller already knows the output size
 * ([out_len] = len + march_html_escape_extra(...)), which it must be exactly. */
size_t march_html_escape_write_n(char *out, size_t out_len, const char *src, size_t len, int attr);

#endif /* MARCH_CTX_ESCAPE_H */
