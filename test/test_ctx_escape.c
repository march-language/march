/* Unit tests for the contextual escapers (runtime/march_ctx_escape.c).
 *
 * Links march_ctx_escape.c ALONE -- no runtime, no allocator -- which is why
 * the escaper core works on plain buffers rather than march_strings.
 *
 * See specs/security/README.md for which escaper applies where, and
 * specs/plans/2026-08-05-contextual-autoescaping.md (Task 3) for the plan. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include "march_ctx_escape.h"

static int failures = 0;
static int checks = 0;

static char *esc(int id, const char *src) {
    size_t n = march_ctx_escape(id, src, strlen(src), NULL);
    char *out = (char *)malloc(n + 1);
    size_t m = march_ctx_escape(id, src, strlen(src), out);
    if (m != n) {
        printf("FAIL sizing pass disagreed with writing pass: %zu vs %zu\n", n, m);
        failures++;
    }
    out[m] = '\0';
    return out;
}

static void expect(int id, const char *src, const char *want, const char *what) {
    checks++;
    char *got = esc(id, src);
    if (strcmp(got, want) != 0) {
        printf("FAIL %s\n  input:    %s\n  expected: %s\n  actual:   %s\n",
               what, src, want, got);
        failures++;
    }
    free(got);
}

static void expect_absent(int id, const char *src, const char *needle,
                          const char *what) {
    checks++;
    char *got = esc(id, src);
    if (strstr(got, needle) != NULL) {
        printf("FAIL %s\n  input:  %s\n  output: %s\n  must not contain: %s\n",
               what, src, got, needle);
        failures++;
    }
    free(got);
}

/* The URL-component encoding, byte by byte: the reference the table + SIMD
   version (march_url_component_write) must agree with on every input. */
static size_t url_component_ref(char *out, const unsigned char *s, size_t n) {
    static const char h[] = "0123456789ABCDEF";
    size_t k = 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = s[i];
        int keep = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~';
        if (keep) out[k++] = (char)c;
        else { out[k++] = '%'; out[k++] = h[c >> 4]; out[k++] = h[c & 15]; }
    }
    return k;
}

/* src[0..n) through the component escaper -- both of march_ctx_escape's
   passes and march_url_component_write -- against url_component_ref. */
static void expect_component_bytes(const unsigned char *src, size_t n, const char *what) {
    checks++;
    char *want = (char *)malloc(3 * n + 1), *a = (char *)malloc(3 * n + 1),
         *b = (char *)malloc(3 * n + 1);
    size_t wn = url_component_ref(want, src, n);
    size_t sized = march_ctx_escape(MARCH_ESC_URL_COMPONENT, (const char *)src, n, NULL);
    size_t an = march_ctx_escape(MARCH_ESC_URL_COMPONENT, (const char *)src, n, a);
    size_t bn = march_url_component_write(b, (const char *)src, n);
    if (sized != wn || an != wn || bn != wn || memcmp(a, want, wn) != 0
        || memcmp(b, want, wn) != 0) {
        printf("FAIL %s (length %zu): sized %zu, written %zu / %zu, want %zu\n",
               what, n, sized, an, bn, wn);
        failures++;
    }
    free(want); free(a); free(b);
}

int main(void) {
    /* ── id agreement with lib/ctxesc/context.ml ──────────────────────────
       Mirrors Context.escaper_id's ordering. If someone reorders that variant
       without touching this list, the wrong escaper would be applied silently.
       This is the one cross-language pairing the table drift check does NOT
       cover. */
    struct { int id; const char *name; } ids[] = {
        { MARCH_ESC_HTML,          "html" },
        { MARCH_ESC_ATTR,          "attr" },
        { MARCH_ESC_URL_COMPONENT, "url_component" },
        { MARCH_ESC_URL_WHOLE,     "url_whole" },
        { MARCH_ESC_CSS_VALUE,     "css_value" },
        { MARCH_ESC_JS_STRING,     "js_string" },
        { MARCH_ESC_NONE,          "none" },
        { MARCH_ESC_CSS_DECL,      "css_decl" },
        { MARCH_ESC_CSS_URL,       "css_url" },
        { MARCH_ESC_JS_EXPR,       "js_expr" },
        { MARCH_ESC_URL_PATH,      "url_path" },
        { MARCH_ESC_CSS_URL_ATTR,  "css_url_attr" },
    };
    for (int i = 0; i < MARCH_ESC__COUNT; i++) {
        checks++;
        if (ids[i].id != i) {
            printf("FAIL escaper id drift: %s is %d, OCaml says %d\n",
                   ids[i].name, ids[i].id, i);
            failures++;
        }
    }

    /* ── HTML (PCDATA) ──────────────────────────────────────────────────── */
    expect(MARCH_ESC_HTML, "plain", "plain", "html passes plain text");
    expect(MARCH_ESC_HTML, "<b>&\"'", "&lt;b&gt;&amp;&quot;&#39;",
           "html escapes the five");
    expect(MARCH_ESC_HTML, "", "", "html handles empty");

    /* ── Attribute values ────────────────────────────────────────────────
       The backtick matters: old IE treated `x` as an attribute delimiter, so a
       value containing one could break out of a double-quoted attribute. */
    expect(MARCH_ESC_ATTR, "a\" onload=\"x", "a&quot; onload=&quot;x",
           "attr neutralises a quote breakout");
    expect_absent(MARCH_ESC_ATTR, "a`b", "`", "attr escapes the backtick");

    /* ── Whole-URL: the scheme allowlist ─────────────────────────────────
       This is the live `href` hole. Every variant below is a real bypass seen
       against naive filters: case, leading whitespace, embedded control
       characters, and a NUL-ish tab that browsers strip before parsing. */
    expect(MARCH_ESC_URL_WHOLE, "javascript:alert(1)",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects javascript:");
    expect(MARCH_ESC_URL_WHOLE, "JaVaScRiPt:alert(1)",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects mixed-case javascript:");
    expect(MARCH_ESC_URL_WHOLE, "  javascript:alert(1)",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects leading-space javascript:");
    expect(MARCH_ESC_URL_WHOLE, "java\tscript:alert(1)",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects tab-split javascript:");
    expect(MARCH_ESC_URL_WHOLE, "java\nscript:alert(1)",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects newline-split javascript:");
    expect(MARCH_ESC_URL_WHOLE, "\x01javascript:alert(1)",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects control-prefixed javascript:");
    expect(MARCH_ESC_URL_WHOLE, "data:text/html,<script>alert(1)</script>",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects data:");
    expect(MARCH_ESC_URL_WHOLE, "vbscript:msgbox(1)",
           MARCH_URL_UNSAFE_REPLACEMENT, "url rejects vbscript:");

    expect(MARCH_ESC_URL_WHOLE, "https://example.com/a?b=c",
           "https://example.com/a?b=c", "url allows https");
    expect(MARCH_ESC_URL_WHOLE, "http://example.com", "http://example.com",
           "url allows http");
    expect(MARCH_ESC_URL_WHOLE, "mailto:a@b.example", "mailto:a@b.example",
           "url allows mailto");
    expect(MARCH_ESC_URL_WHOLE, "/relative/path", "/relative/path",
           "url allows a root-relative path");
    expect(MARCH_ESC_URL_WHOLE, "../up", "../up", "url allows a relative path");
    expect(MARCH_ESC_URL_WHOLE, "//cdn.example/x", "//cdn.example/x",
           "url allows scheme-relative");
    expect(MARCH_ESC_URL_WHOLE, "#frag", "#frag", "url allows a bare fragment");
    /* A colon AFTER the first path segment is not a scheme. */
    expect(MARCH_ESC_URL_WHOLE, "/a/b:c", "/a/b:c",
           "url allows a colon later in the path");
    /* Even an allowed URL must not break out of the attribute it sits in. */
    expect_absent(MARCH_ESC_URL_WHOLE, "https://e.com/\"onload=\"x", "\"",
           "url escapes quotes in an allowed URL");

    /* ── URL component (percent-encoding) ────────────────────────────────── */
    expect(MARCH_ESC_URL_COMPONENT, "a b", "a%20b", "component encodes space");
    expect(MARCH_ESC_URL_COMPONENT, "a&b=c", "a%26b%3Dc",
           "component encodes separators");
    expect(MARCH_ESC_URL_COMPONENT, "a/b", "a%2Fb", "component encodes slash");
    expect(MARCH_ESC_URL_COMPONENT, "aZ0-_.~", "aZ0-_.~",
           "component leaves unreserved alone");

    /* ── URL component: the one-pass table + SIMD version ──────────────────
       Unreserved 16-byte chunks are checked with one vector compare and
       copied whole; anything else goes byte by byte.  Every length around
       the chunk size, a reserved byte at every position, every byte value,
       and a seeded sweep, all against the byte-by-byte reference. */
    {
        unsigned char buf[300];
        for (size_t n = 0; n <= 70; n++) {
            for (size_t i = 0; i < n; i++)
                buf[i] = (unsigned char)"abcXYZ019-_.~"[i % 13];
            expect_component_bytes(buf, n, "component keeps an unreserved run");
        }
        for (size_t pos = 0; pos < 33; pos++) {
            const unsigned char bad[] = { ' ', '/', '?', '#', '%', '&', 0x00, 0x7f, 0x80, 0xff, '`', '@' };
            for (size_t j = 0; j < sizeof bad; j++) {
                memset(buf, 'a', 33);
                buf[pos] = bad[j];
                expect_component_bytes(buf, 33, "component encodes a reserved byte at each position");
            }
        }
        for (int c = 0; c < 256; c++) buf[c] = (unsigned char)c;
        expect_component_bytes(buf, 256, "component encodes every byte value");
        int before = failures;
        uint64_t x = 0x9E3779B97F4A7C15ULL;
        for (int it = 0; it < 200000; it++) {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            size_t n = (size_t)(x % 120);
            int mode = (int)((x >> 8) % 3);
            for (size_t i = 0; i < n; i++) {
                x ^= x << 13; x ^= x >> 7; x ^= x << 17;
                buf[i] = mode == 0 ? (unsigned char)x
                       : mode == 1 ? (unsigned char)"abcdefghijklmnopqrstuvwxyz0123456789-_.~"[x % 40]
                       : (unsigned char)"aZ9-_.~/ ?#%&\x01\xc3\xa9\xff"[x % 19];
            }
            expect_component_bytes(buf, n, "component agrees with the reference (seeded sweep)");
            if (failures - before > 5) break;
        }
    }

    /* ── URL path: a component that refuses a dot segment ──────────────────
       `/users/${id}/edit` with id = `..` renders `/users/../edit`, which the
       URL parser resolves to `/edit`. `%2e` is `.` to that parser, so the
       value is replaced rather than encoded. */
    expect(MARCH_ESC_URL_PATH, "..", "zSoyz", "path refuses a double-dot segment");
    expect(MARCH_ESC_URL_PATH, ".", "zSoyz", "path refuses a single-dot segment");
    expect(MARCH_ESC_URL_PATH, "....", "zSoyz", "path refuses any all-dot value");
    expect(MARCH_ESC_URL_PATH, "%2e%2e", "%252e%252e",
           "path encodes the percent of a pre-encoded dot");
    expect(MARCH_ESC_URL_PATH, "../admin", "..%2Fadmin",
           "path encodes the slash of a traversal");
    expect(MARCH_ESC_URL_PATH, "0.2.3", "0.2.3", "path keeps a version");
    expect(MARCH_ESC_URL_PATH, "a b", "a%20b", "path encodes like a component");
    expect(MARCH_ESC_URL_PATH, "", "", "path handles empty");
    expect(MARCH_ESC_URL_COMPONENT, "..", "..",
           "a query component keeps dots: `?q=..` is data");

    /* ── JS string ───────────────────────────────────────────────────────
       `</script` ends a script element even inside a JS string literal, and
       U+2028/U+2029 are line terminators in JS but not in JSON. */
    expect_absent(MARCH_ESC_JS_STRING, "</script>", "</script",
                  "js escapes a script close");
    expect_absent(MARCH_ESC_JS_STRING, "<!--", "<!--", "js escapes a comment open");
    /* NUMERIC, not a backslash escape: a JS string can sit inside an HTML
       attribute (onclick="f('${x}')"), and `\"` still contains a raw `"` that
       ends the attribute. */
    expect(MARCH_ESC_JS_STRING, "a\"b", "a\\u0022b",
           "js escapes a double quote numerically, so it cannot end an on* attr");
    expect(MARCH_ESC_JS_STRING, "a'b", "a\\u0027b",
           "js escapes a single quote numerically too");
    expect_absent(MARCH_ESC_JS_STRING, "x\" onerror=\"alert(1)", "\"",
                  "js string emits no raw double quote at all");
    expect(MARCH_ESC_JS_STRING, "a\\b", "a\\\\b", "js escapes a backslash");
    expect(MARCH_ESC_JS_STRING, "a\nb", "a\\nb", "js escapes a newline");
    expect(MARCH_ESC_JS_STRING, "\xe2\x80\xa8", "\\u2028", "js escapes U+2028");
    expect(MARCH_ESC_JS_STRING, "\xe2\x80\xa9", "\\u2029", "js escapes U+2029");

    /* ── JS expression position ──────────────────────────────────────────
       The escaper that did not exist until 2026-08-20, when every script
       context got MARCH_ESC_JS_STRING instead and `<script>var x = ${p}`
       executed p. There is no encoding that makes an arbitrary string safe as
       bare JS code, so this one refuses to produce code at all: it wraps the
       value in quotes of its OWN and hands back an inert string literal.

       The two properties that matter, asserted separately below because they
       fail independently:
         1. the value cannot escape the JS literal, and
         2. the OUTPUT contains no raw quote byte except the two delimiters,
            so it can also sit inside a double-quoted HTML attribute. A
            backslash-escaped quote would satisfy (1) and fail (2) -- HTML has
            never heard of the backslash. */
    expect(MARCH_ESC_JS_EXPR, "alert(document.cookie)",
           "'alert(document.cookie)'",
           "js_expr renders a payload as an inert string, not as code");
    expect(MARCH_ESC_JS_EXPR, "", "''", "js_expr handles empty");
    expect(MARCH_ESC_JS_EXPR, "a'b", "'a\\u0027b'",
           "js_expr escapes its own delimiter numerically");
    expect(MARCH_ESC_JS_EXPR, "a\"b", "'a\\u0022b'",
           "js_expr escapes the double quote numerically too, for on* attrs");
    expect(MARCH_ESC_JS_EXPR, "a\\b", "'a\\\\b'",
           "js_expr escapes a backslash, so it cannot escape the delimiter");
    expect_absent(MARCH_ESC_JS_EXPR, "');alert(1);('", "';",
                  "js_expr: a quote-and-semicolon breakout cannot close it");
    expect_absent(MARCH_ESC_JS_EXPR, "</script><script>alert(1)</script>",
                  "</script", "js_expr escapes a script close");
    expect_absent(MARCH_ESC_JS_EXPR, "x\" onerror=\"alert(1)", "\"",
                  "js_expr emits no raw double quote: safe in an on* attribute");
    expect(MARCH_ESC_JS_EXPR, "\xe2\x80\xa8", "'\\u2028'",
           "js_expr escapes U+2028, which would end the JS line");
    /* The honest-input direction of the same bug: the string escaper turned
       arithmetic into a syntax error. It is a string now -- not arithmetic,
       but valid JS whose value is the text the author wrote. */
    expect(MARCH_ESC_JS_EXPR, "1 < 2 && 3 > 2",
           "'1 \\u003c 2 \\u0026\\u0026 3 \\u003e 2'",
           "js_expr renders honest input as valid JS rather than a syntax error");

    /* ── CSS ─────────────────────────────────────────────────────────────
       Two positions. A VALUE (after `:`) may not contain `:` or `;` -- either
       would let it start a new declaration. A DECLARATION list (start of the
       attribute, or after `;`) may.

       Both allow an allowlisted set of functions. An earlier version escaped
       every `(`, which was safe but broke real forgepm templates -- the two
       cases marked "regression" below are verbatim from
       forgepm/lib/forgepm/web/pages.march. */
    expect(MARCH_ESC_CSS_VALUE, "red", "red", "css value passes an identifier");
    expect(MARCH_ESC_CSS_VALUE, "#fff", "#fff", "css value passes a hex colour");
    expect(MARCH_ESC_CSS_VALUE, "transparent", "transparent",
           "css value passes a keyword");

    /* regression: pages.march:336 -- `color = "var(--text-muted)"` */
    expect(MARCH_ESC_CSS_VALUE, "var(--text-muted)", "var(--text-muted)",
           "css value passes an allowlisted var()");
    expect(MARCH_ESC_CSS_VALUE, "rgba(34,211,238,0.35)", "rgba(34,211,238,0.35)",
           "css value passes rgba()");
    expect(MARCH_ESC_CSS_VALUE, "calc(100% - 4px)", "calc(100% - 4px)",
           "css value passes calc()");

    /* regression: pages.march:714 -- a whole declaration list after a `;` */
    expect(MARCH_ESC_CSS_DECL,
           "border:1px solid rgba(34,211,238,0.35);background:transparent",
           "border:1px solid rgba(34,211,238,0.35);background:transparent",
           "css decl passes a declaration list");

    /* A value must NOT be able to start a new declaration. */
    expect_absent(MARCH_ESC_CSS_VALUE, "red;background:url(x)", ";",
                  "css value escapes a semicolon");
    expect_absent(MARCH_ESC_CSS_VALUE, "red;background:url(x)", ":",
                  "css value escapes a colon");

    /* The allowlist is what keeps the parens safe -- these are not on it. */
    expect_absent(MARCH_ESC_CSS_VALUE, "expression(alert(1))", "(",
                  "css neutralises expression()");
    expect_absent(MARCH_ESC_CSS_DECL, "background:url(javascript:x)", "(",
                  "css decl escapes url()");
    expect_absent(MARCH_ESC_CSS_VALUE, "image-set(x)", "(",
                  "css escapes image-set()");
    expect_absent(MARCH_ESC_CSS_VALUE, "attr(href)", "(", "css escapes attr()");
    expect_absent(MARCH_ESC_CSS_VALUE, "element(#x)", "(", "css escapes element()");
    /* A known-good name must not smuggle an unknown one alongside it. */
    expect_absent(MARCH_ESC_CSS_VALUE, "var(--a) expression(1)", "expression(",
                  "one bad function poisons the whole value");
    /* Unbalanced parens fall back to the strict form. */
    expect_absent(MARCH_ESC_CSS_VALUE, "var(--a", "(",
                  "css escapes unbalanced parens");
    expect_absent(MARCH_ESC_CSS_VALUE, "a\"b", "\"", "css escapes a quote");
    expect_absent(MARCH_ESC_CSS_VALUE, "a/*x*/b", "/", "css escapes a comment");
    expect_absent(MARCH_ESC_CSS_DECL, "@import url(x)", "@", "css escapes @import");
    /* A byte of a non-ASCII character stays: a CSS escape names a code point,
       so `\\C3 \\A9 ` showed two other characters instead of U+00E9. */
    expect(MARCH_ESC_CSS_VALUE, "Noto Sans \xE6\x97\xA5", "Noto Sans \xE6\x97\xA5",
           "css value keeps non-ASCII text");
    expect(MARCH_ESC_CSS_VALUE, "\"\xC3\xA9\"", "\\22 \xC3\xA9\\22 ",
           "css value keeps non-ASCII text beside an escaped quote");
    /* It is part of the function's name, so this is not a call of var(). */
    expect_absent(MARCH_ESC_CSS_VALUE, "\xC3\xA9var(1)", "(",
                  "css does not take a name that ends in var for var");

    /* ── CSS url() ───────────────────────────────────────────────────────
       Safe in the intersection of URL, CSS url-token and HTML attribute. The
       first case is the regression: esc_css mangled the slashes and broke a
       perfectly good relative URL. */
    expect(MARCH_ESC_CSS_URL, "/img/logo.png", "/img/logo.png",
           "css url keeps a relative path intact");
    expect(MARCH_ESC_CSS_URL, "https://cdn.example/a.png?v=2&x=1",
           "https://cdn.example/a.png?v=2&x=1",
           "css url keeps a query string intact");
    expect(MARCH_ESC_CSS_URL, "javascript:alert(1)", MARCH_URL_UNSAFE_REPLACEMENT,
           "css url rejects javascript:");
    expect(MARCH_ESC_CSS_URL, "  JaVaScRiPt:alert(1)", MARCH_URL_UNSAFE_REPLACEMENT,
           "css url rejects an obfuscated javascript:");
    /* must not close the url(), the CSS string, the HTML attribute, or a
       <style> element */
    expect_absent(MARCH_ESC_CSS_URL, "a)b", ")", "css url escapes a close paren");
    expect_absent(MARCH_ESC_CSS_URL, "a(b", "(", "css url escapes an open paren");
    expect_absent(MARCH_ESC_CSS_URL, "a\"b", "\"", "css url escapes a quote");
    expect_absent(MARCH_ESC_CSS_URL, "a'b", "'", "css url escapes an apostrophe");
    expect_absent(MARCH_ESC_CSS_URL, "a</style>b", "<", "css url escapes a tag open");
    expect_absent(MARCH_ESC_CSS_URL, "a\\b", "\\", "css url escapes a backslash");
    expect_absent(MARCH_ESC_CSS_URL, "a b", " ", "css url escapes a space");

    /* ── CSS url() in a style ATTRIBUTE ──────────────────────────────────
       The browser decodes the attribute's character references before the
       CSS parser runs. Until 2027-01-01 both positions shared one escaper,
       which keeps `&`: `x&#41;;position:fixed` was written as it is, decoded
       to `x);position:fixed`, and the value had closed the url( and written
       a declaration. The attribute form writes `&` as `&amp;`. */
    expect(MARCH_ESC_CSS_URL_ATTR, "x&#41;;position:fixed;top:0",
           "x&amp;#41;;position:fixed;top:0",
           "css url in an attribute: a numeric reference stays text");
    expect(MARCH_ESC_CSS_URL_ATTR, "x&#39;&#41;;top:0;x:url(&#39;",
           "x&amp;#39;&amp;#41;;top:0;x:url%28&amp;#39;",
           "css url in an attribute: nor can it close a quoted url");
    expect(MARCH_ESC_CSS_URL_ATTR, "javascript&#58;alert(1)",
           "javascript&amp;#58;alert%281%29",
           "css url in an attribute: a reference cannot spell a scheme");
    expect(MARCH_ESC_CSS_URL_ATTR, "a&rpar;b", "a&amp;rpar;b",
           "css url in an attribute: a named reference stays text");
    expect(MARCH_ESC_CSS_URL_ATTR, "https://cdn.example/a.png?v=2&x=1",
           "https://cdn.example/a.png?v=2&amp;x=1",
           "css url in an attribute: a query separator decodes back to &");
    expect(MARCH_ESC_CSS_URL_ATTR, "/img/logo.png", "/img/logo.png",
           "css url in an attribute keeps a relative path intact");
    expect(MARCH_ESC_CSS_URL_ATTR, "javascript:alert(1)", MARCH_URL_UNSAFE_REPLACEMENT,
           "css url in an attribute rejects javascript:");
    expect_absent(MARCH_ESC_CSS_URL_ATTR, "a)b", ")", "css url in an attribute escapes a close paren");
    expect_absent(MARCH_ESC_CSS_URL_ATTR, "a\"b", "\"", "css url in an attribute escapes a quote");
    expect_absent(MARCH_ESC_CSS_URL_ATTR, "a'b", "'", "css url in an attribute escapes an apostrophe");
    /* A <style> body decodes nothing: `&amp;` there would be five bytes of
       the URL. The body form keeps `&`. */
    expect(MARCH_ESC_CSS_URL, "x&#41;", "x&#41;",
           "css url in a style body keeps & (no reference is decoded there)");

    /* ── None ────────────────────────────────────────────────────────────── */
    expect(MARCH_ESC_NONE, "<b>&", "<b>&", "none passes through verbatim");

    printf("%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
