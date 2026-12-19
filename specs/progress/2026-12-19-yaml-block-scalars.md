# `Yaml.parse` reads literal and folded block scalars

Follow-up to PR #1575, which turned a block scalar header from silently dropped content into
the error "block scalars (| and >) are not supported". That left 15 of the repo's 17 tracked
`.yml`/`.yaml` files (every workflow with `run: |`) unparseable.

## What changed (`stdlib/yaml.march`)

- **Header.** `|` or `>`, then at most one chomping indicator (`-` strip, `+` keep) and at
  most one indentation digit 1-9, in either order. `collect_to_eol` already drops a trailing
  `# comment`. A token made only of `|`/`>` and indicator characters that is not a valid
  header (`|0`, `|--`) is the error "invalid block scalar header". Any other token starting
  with `|` or `>` stays a plain scalar, as before.
- **Where.** After `key:` (`block_map`) and `- ` (`block_seq`), both through
  `parse_inline_value`, which now takes the enclosing collection's indent; and in
  `block_go`'s plain-scalar path, where the indent comes from the innermost open collection
  (`stack_indent`, -1 at the top level, so `--- |` and a bare `>` document work).
- **Content indent.** Explicit: parent indent plus the digit, counting from column 0 at the
  top level (so `--- |1` reads ` echo hi` as `echo hi`), as libyaml and PyYAML do; the
  spec's literal reading would count from -1. Auto: the indent of the first
  line holding more than spaces, which must exceed the parent's; a leading space-only line
  wider than it is the error "a leading blank line is more indented than the block scalar's
  content". With no such line the body is empty.
- **Body.** Read with raw byte indices (`bs_line`, `bs_lines`). It ends at the first
  non-space line indented less than the content indent, at the end of input, or (only when
  the content indent is 0) at a `---`/`...` marker. Text is taken as is: `#`, `: `, `- `,
  quotes and braces are literal. A `\r` before a line break is dropped, so CRLF reads as LF.
  Tabs are not indentation: a line starting with a tab before the content indent ends the
  scalar.
- **Value** (`bs_value`, `bs_fold`). Literal joins lines with `\n`. Folded turns a single break
  between two ordinary lines into a space, each blank line into `\n`, and keeps the breaks
  around more-indented lines (first byte past the indent is a space or tab). Chomping: clip
  keeps one final newline, strip none, keep the final newline plus one per trailing blank
  line. A body ending at end of input with no newline gets none (spec: `end-of-input`). An
  empty body is `""` for clip and strip. Always `YStr`, never coerced.
- Parsing resumes at the line that ended the scalar, so following keys and items at the
  parent level are kept.
- Docs: module header comment and `Yaml.parse` doc updated; a new `march>` doctest.
- `Yaml.to_string` unchanged: it still writes multi-line strings double-quoted with `\n`
  escapes, and a test checks they read back equal.

## Not supported (deliberately)

- Block scalars in flow context are not YAML either; `[`/`{` content is unaffected.
- A `#` directly after the header with no space before it (`|#x`) is accepted as a comment;
  the spec requires a space. `collect_to_eol` has always treated `#` this way.
- Trailing comment lines inside the chomped tail are handled by the usual blank/comment
  skipping after the scalar, not as part of the scalar's grammar; the value is the same.

## Verification

- `test/stdlib/test_yaml.march`: new "Block scalars" group (14 tests: literal/folded with
  clip/strip/keep, blank and more-indented lines in folded text, `|2` with a leading-space
  first line, header comments, raw body text, `- |`, two scalars in a row, depth 2, empty
  body, CRLF, EOF with no newline, top level, errors, `to_string` round trip). 13 tests in the file failed
  before the change; 68/68 pass interpreted and compiled (`--compile --test`).
- Repo YAML: 2/17 tracked files parsed before, 17/17 after. Every multi-line string in all
  17 files (107) matches PyYAML 6.0.3's value byte for byte.
- Review follow-up: a differential fuzz against PyYAML (about 2,900 documents) found no
  mismatch inside maps and sequences. It found two things, fixed here: a top-level `|1`
  counted from -1 (see Content indent), and CRLF after a `key:` that opens a nested
  collection failed with "unexpected content after the document", because
  `peek_key_colon_go` did not accept `:` followed by `\r` (the quoted-key check already
  did). That CRLF bug predates block scalars. Tests: "a top-level indentation digit counts
  from column 0" and "CRLF after a key that opens a nested collection".
