# Stdlib fuzz bugs: fix plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fix every bug the 2026-12-17 stdlib fuzzing pass confirmed, and leave a regression test for each.

**Architecture:** Bugs are grouped by shared root cause into tasks that each land on their own. Compiler and builtin fixes go first, because `Yaml`, `Uri`, `Decimal` and `DateTime` inherit the builtins' behaviour. Anything that can differ between backends is pinned by one fixture diffed on every backend it runs on.

**Tech Stack:** OCaml 5.5.1 (`lib/`), C (`runtime/`), JS (`runtime/march_runtime.mjs`), March (`stdlib/`), dune, alcotest.

**Spec:** the todo files `specs/todos/2026-12-17-*.md`. Each holds the repro, actual and expected output, and cause. This plan only records the decisions they leave open.

**Status:** plan only; nothing here is implemented.

## Global Constraints

- Build and test from the worktree with `--root .`. Never `eval $(opam env)`.
- TDD: run the todo's repro as a failing test before changing code.
- Each task moves its todo(s) with `git mv specs/todos/X specs/progress/X` and adds a bullet under `## [Unreleased]` in `CHANGELOG.md`, in the same commit as the fix.
- Stage files by name. No attribution lines in commits or PRs.
- After editing `runtime/*.c`, run a full `dune build --root .`: building only `bin/main.exe` does not restage the runtime.
- A builtin change covers all four implementations: `lib/eval/eval_builtins.ml`, `runtime/march_runtime.c` or `march_extras.c`, `runtime/march_runtime_wasm.c`, `runtime/march_runtime.mjs`.
- Changed `doc` strings in `stdlib/` keep their `march>` examples true.
- Before each PR: `scripts/affected.sh --run`. Before merge: `scripts/run-tests.sh`.

**Parity fixture** (used by several tasks): `test/native/<name>.march` plus `<name>.expected`, with the compiled, interpreted and `--target js` rules copied from `string_to_float_grammar` (`test/dune:13796-13844`), all diffed against the one `.expected`. Leave out the JS rules only where a task says so. A new native fixture also needs the refine-audit baseline regenerated.

## Review Focus

1. Comparing two 200,000-element lists of a type with a handwritten `Eq` must not overflow the stack (Task 1).
2. A program with no handwritten `Eq` must get byte-identical IR for `==`, so nothing slows down (Task 1).
3. `Stats.correlation` on a constant list such as `[0.1, 0.1, 0.1]` must still panic "zero standard deviation", not divide by rounding noise (Task 8).
4. YAML that parses correctly today, including comments and blank lines after the last value, must not start failing once leftover content is an error (Task 14).
5. An empty or whitespace-only CSV line, and a file with no final newline, must give the same rows in both modes (Task 4).

## Tasks at a glance

In recommended landing order: crashes and silent wrong answers in compiled programs come first.

| PR | Tasks | Covers |
|---|---|---|
| 1 | 18, 19, 20 | compiled crashes and corruption: curried floats, `Some(None)`, RingBuf |
| 2 | 1, 21 | compiled `==`: user `Eq`, long lists |
| 3 | 22, 23, 24 | hashing, Hamt, List and Range limits |
| 4 | 2, 3, 4, 5 | interpreter-vs-compiled builtins: ints, base64, CSV, small ones |
| 5 | 6, 7, 8, 9 | Decimal, BigInt, Stats, DateTime |
| 6 | 10, 11, 12, 13 | TOML, float writing |
| 7 | 14, 15, 16, 17 | YAML, XML, Regex, Path, Uri |
| 8 | 25 | keep the fuzzers |

PRs 5, 6 and 7 need Task 2 (through Tasks 6, 9, 11, 13 and 17), and PR 8 comes last. The others are independent. No fix here has been tried: the causes come from reading the source, TIR and IR. Where a task says "confirm first", its fix is the least certain part.

---

### Task 1: Compiled `==` uses the type's `Eq` impl

Todo: `compiled-eq-ignores-user-impl-eq`.

**Files:**
- Modify: `lib/tir/mono.ml` (beside `ord_helper_of_op`, `implicit_callees` and the `ord_helper` rule), `lib/tir/mono.mli`, `lib/tir/lower.ml:979` (where `stdlib_impl_syms` is filled), `stdlib/prelude.march` (beside the tuple `Ord` impls and `__ord_lt`)
- Test: `test/native/user_eq_dispatch.march` (parity fixture), `test/dune`

**Interfaces:**
- Produces: `Mono.eq_helper_of_op : string -> string option` (`"=="` to `"__eq_op"`, `"!="` to `"__ne_op"`); `Mono.derived_impl_syms : (string, unit) Hashtbl.t`; prelude `pfn __eq_op(a, b) do eq(a, b) end` and `pfn __ne_op(a, b) do not(eq(a, b)) end`.

**Decisions:**
- Follow the `Ord` rule: rewrite in Mono, not at lowering, because a generic `when Eq(t)` function only learns its type there.
- Route only when a **handwritten** `Eq` is reachable. Define `needs_eq_dispatch : Tir.ty -> bool`: true if the type's resolved `eq` impl is neither derived nor one of the prelude containers (`List`, `Option`, `Result`, tuples); for derived impls and containers, true if it holds for any type argument or constructor/record field type. Keep a visited set for recursive types. Otherwise leave `==` alone, so the emitter's structural compare stays.
- An impl is derived when its span file is `"<none>"` (see the comment at `lib/desugar/desugar_derive.ml:60`). Record it at `lower.ml:979`.
- Exclude SIMD vector types, which `llvm_emit_arith.ml` already handles.
- Add the helper and the `eq` impls to `implicit_callees`, or `Dce_pre_mono` prunes them.
- Tuples: add `impl Eq` for 2- to 5-tuples to the prelude. That fixes both backends.
- `impl Eq(List(a))` recurses through `x == y && eq(xr, yr)`. Rewrite that arm as `if x == y do eq(xr, yr) else false end` so it is a tail call.
- An impl that calls `==` on its own type (`fn eq(a, b) do a == b end`) appears to loop forever interpreted today (no output in 20 s), and will now also recurse compiled. Accept it and say so in the changelog.

- [ ] **Step 1: Write the fixture.** With `Frac` from the todo, `x = Frac(1, 2)`, `y = Frac(2, 4)`, print one line each, all `true`: `x == y`; `geq(x, y)` for `pfn geq(a : t, b : t) : Bool when Eq(t)`; `Some(x) == Some(y)`; `[x] == [y]`; `Ok(x) == Ok(y)`; `(x, 1) == (y, 1)`; `Derived(x) == Derived(y)`; `List.member([x], y)`; `Decimal.from_string("1.0") == Decimal.from_string("1.00")`; `not(x != y)`; and two 200,000-element lists of `Frac(1, 2)` / `Frac(2, 4)` compared with `==`.
- [ ] **Step 2: Run it.** `dune build --root . @runtest` on the new rules. Expected: compiled prints `false` for the `Frac` comparisons; interpreted prints `false` for the tuple line.
- [ ] **Step 3: Implement** the prelude impls and helpers, `derived_impl_syms`, `needs_eq_dispatch` and the rewrite.
- [ ] **Step 4: Run it again.** Expected: compiled, interpreted and JS all match.
- [ ] **Step 5: Prove nothing else moved.** `scripts/oracle-base.sh ir`. The prelude change adds functions, so expected changes are limited to fixtures that compare a type with a handwritten `Eq`, or compare tuples or lists; read every other difference before accepting it. Run `scripts/run-tests.sh compiler codegen stdlib` and `bench/list_ops.march` compiled, before and after.
- [ ] **Step 6: Commit.** `fix: compiled == and != use the type's Eq impl`

### Task 2: One decimal grammar for `string_to_int`

Todo: `string-to-int-grammar-differs-interp-vs-compiled`.

**Files:**
- Modify: `lib/eval/eval_builtins.ml:563`, `runtime/march_runtime.c:2138`, `runtime/march_runtime_wasm.c:496`, `runtime/march_runtime.mjs:193`, `stdlib/yaml.march:382` (`coerce_scalar`), `stdlib/string.march` (`to_int` doc)
- Test: `test/native/string_to_int_grammar.march` (parity fixture), `test/stdlib/test_yaml.march`

**Interfaces:**
- Produces: `string_to_int(s)` is `Some(n)` exactly when the **whole** string, by length, matches `[+-]?[0-9]+` and fits the target's Int range. Tasks 6, 9, 11 and 17 rely on this.

**Decisions:**
- Keep `+5`, `007` and `-0`: the interpreter and native both accept them today. Check what JS does with each before writing its scanner, and make it match.
- JS stays `None` outside the safe-integer range, and wasm32 `None` outside 31 bits. Keep those inputs out of the shared fixture.
- Keep the interpreter's existing narrow-host (browser REPL) branch.
- YAML keeps hex and octal, now in both modes: `coerce_scalar` itself reads `0x[0-9a-fA-F]+` and `0o[0-7]+` as `YInt` (YAML 1.2 core schema). `0b101` and `1_000` are strings.
- YAML floats: call `string_to_float` only when the text starts with a digit, `+`, `-` or `.`, so `infinity` and `nan(1)` are strings. Accept `.inf`, `-.inf` and `.nan`.

- [ ] **Step 1: Write the fixture.** `Some`: `"0"`, `"5"`, `"-5"`, `"+5"`, `"007"`, `"-0"`. `None`: `""`, `"-"`, `"+"`, `"--5"`, `" 1"`, `"1 "`, `"\t1"`, `"1_000"`, `"1_"`, `"0x10"`, `"0b11"`, `"0o7"`, `"0u7"`, `12` followed by a NUL byte and `abc`, `"1.0"`, `"99999999999999999999"`. In a native/interpreter-only fixture: `"4611686018427387903"` and `"-4611686018427387904"` are `Some`, one past each is `None`.
- [ ] **Step 2: Run it.** Expected: each backend fails on its own rows.
- [ ] **Step 3: Implement** a hand-written scanner in each of the four files.
- [ ] **Step 4: Add the YAML tests:** `a: 0x1F` is `YInt(31)`, `a: 0o17` is `YInt(15)`, `a: 1_000` is `YStr("1_000")`, `a: infinity` is `YStr("infinity")`, `a: .inf` is a `YFloat`. Fix `coerce_scalar`.
- [ ] **Step 5: Run** the fixtures and `scripts/run-tests.sh stdlib_march`. Expected: pass.
- [ ] **Step 6: Commit.** `fix: string_to_int accepts one decimal grammar on every backend`

### Task 3: Strict `Base64.decode` when compiled

Todo: `base64-decode-compiled-accepts-invalid-input`.

**Files:**
- Modify: `runtime/march_extras.c:777`
- Test: `test/native/base64_decode_strict.march` (parity fixture; include JS only if `base64_decode` already builds there)

**Decisions:** Accept only a length divisible by 4 with `=` solely as the last one or two bytes. Fix the comment that says whitespace is ignored if the table rejects it. `url_decode` pads its input first, so unpadded URL-safe input keeps working. The error text stays `base64_decode: invalid character` for a bad byte; use the interpreter's message for a bad length or padding.

- [ ] **Step 1: Write the fixture.** `Err` from `Base64.decode` for `"A"`, `"AB"`, `"ABCDE"`, `"AB=C"`, `"=AAA"`, `"===="`, `"AAAA===="`, `"AA==AAAA"`, `"AB\nCD"`. `Ok` for `""`, `"AA=="`, `"AAA="`, `"AAAA"`. `Base64.url_decode("AB")` is `Ok`, `Base64.url_decode("A")` is `Err`.
- [ ] **Step 2: Run it.** Expected: compiled prints `Ok` for invalid rows.
- [ ] **Step 3: Implement, rebuild, rerun.** Expected: both modes match.
- [ ] **Step 4: Commit.** `fix: compiled Base64.decode rejects bad length and padding`

### Task 4: One CSV reader behaviour

Todos: `csv-compiled-truncates-fields-over-64k`, `csv-interp-and-compiled-disagree`.

**Files:**
- Modify: `runtime/march_runtime.c` (`csv_parse_row_fields`), `lib/eval/eval_net.ml:40-135`, `stdlib/csv.march` (`each_row`, `read_all`, `each_row_with_header`)
- Test: `test/native/csv_reader_parity.march` (parity fixture, no JS)

**Decisions:**
- The interpreter's state machine is the reference, with its CR bug fixed. A quote opens a quoted field only at the start of a field. After a closing quote, other characters are literal.
- In the C reader, replace `char buf[65536]` with a growing heap buffer, freed on every return path. Pass the delimiter as `unsigned char`.
- In the interpreter, a byte read after a bare `\r` that is not `\n` must be given back for the next row. Add a one-byte pushback to the reader record; do not seek, since the source may be a pipe.
- A delimiter that is not exactly one byte is an `Err` from the three stdlib functions, saying the delimiter must be a single byte. Use an existing Csv error constructor.

- [ ] **Step 1: Write the fixture** from the todo's table. Expected rows: `a,b\rc,d\r` gives `[["a","b"],["c","d"]]`; `a"b,c\nd,e\n` gives `[["a\"b","c"],["d","e"]]`; ` "a",c` gives `[[" \"a\"","c"]]`; a lone `""` with no newline gives `[[""]]`. Add field sizes 70,000 (plain) and 80,000 (quoted, with newlines), `a\n\nb`, `a,b` with no final newline, `"unterminated`, the delimiter `"é"`, and the first case again in `:simple` mode.
- [ ] **Step 2: Run it.** Expected: both modes fail on different rows.
- [ ] **Step 3: Implement both readers.** Expected after: both match.
- [ ] **Step 4: Run the fixture under the sanitizer** (`MARCH_SANITIZE=1`). Expected: clean.
- [ ] **Step 5: Commit.** `fix: CSV reads the same rows interpreted and compiled, at any field size`

### Task 5: Small builtin differences and hangs

Todos: `string-to-codepoints-invalid-utf8`, `builtin-divergences-trim-formfeed-and-escapes`, `unbounded-repeat-and-int-pow-hangs`.

**Files:**
- Modify: `lib/eval/eval_builtins.ml` (`string_trim`, `string_repeat`, `int_pow`, `string_to_codepoints`), `runtime/march_runtime.c` (`march_string_repeat`, `march_string_to_codepoints`), `runtime/march_extras.c` (`cb_put_escaped`), `runtime/march_runtime.mjs` (the three `trim` functions), `stdlib/string.march:675` (`decode_go`)
- Test: `test/native/string_builtin_parity.march` (parity fixture)

**Decisions:**
- `trim` strips only space, tab, `\n` and `\r`, as documented. JS `trim()` also strips Unicode spaces, so it needs its own loop.
- Nested strings escape control bytes the way `Test_report.quote` does, which is what the interpreter already uses. Change native `cb_put_escaped` and JS `march_show_str`, and update the stale comment. This also closes `specs/todos/2026-12-16-nested-string-control-byte-escape-differs.md`.
- Codepoint decoding follows RFC 3629: check continuation bytes, and reject overlong forms, surrogates and values above 0x10FFFF. An invalid lead byte gives its own value and advances one byte. So `[240, 159, 152]` gives `[240, 159, 152]`.
- `string_repeat` returns `""` at once when the string is empty or `n <= 0`. The interpreter reports `string too large (repeat overflow)` when the size overflows.
- The interpreter's `int_pow` squares and multiplies with `int_wrapping_mul`, keeping today's wrapping results.
- `pad_left` / `pad_right` with a fill that is not one byte breaks a documented precondition. Leave it, and drop it from the todo.

- [ ] **Step 1: Write the fixture** with the todos' inputs, plus `String.repeat("", 100000000000000)`, `int_pow(1, 100000000000)`, `int_pow(3, 50)`, and codepoints of `[195, 97]` giving `[195, 97]`, `[192, 128]` giving `[192, 128]`, `[237, 160, 128]` giving `[237, 160, 128]`, and `"é€😀"` giving `[233, 8364, 128512]`. Raw-byte cases run on JS too (`string_builtin_bytes`): the JS runtime stores a byte outside valid UTF-8 as U+F700 + byte, which its `string_to_codepoints` maps back. Keep `int_pow` results past 2^53 native/interpreter-only (`builtin_wide_limits`).
- [ ] **Step 2: Run, implement, rerun.** Expected: fails first (the two hangs need a time limit), then all backends match.
- [ ] **Step 3: Commit.** `fix: trim, escapes, codepoints, repeat and int_pow agree across backends`

### Task 6: `Decimal` overflow

Todos: `decimal-pow10-overflows-at-scale-16`, `decimal-parse-returns-zero-on-overflow`. Needs Task 2.

**Files:** Modify `stdlib/decimal.march:46` (`pow10`) and `:103-186` (`from_string`, `parse`). Test `test/stdlib/test_decimal.march`.

**Interfaces:** Produces `pfn parse_coefficient(s : String) : Option((Int, Int))` (coefficient, scale), used by both `parse` and `from_string`.

**Decisions:** `pow10` stops squaring once the remaining exponent is 1. `parse` returns `None` when the coefficient does not fit. `from_string` keeps its documented zero for unparsable input, and its doc says that this includes overflow.

- [ ] **Step 1: Write the tests.** `add(1, 0.0000000000000001)` prints `1.0000000000000001`; `div(1, 3, 16)` prints `0.3333333333333333`; comparing `1` with `0.0000000000000001` gives 1; scale 18 works; `parse` is `None` for the todo's overflowing inputs and `Some` for `"4611686018427387903"` and `"-4611686018427387904"`.
- [ ] **Step 2: Run, implement, rerun** (`scripts/run-tests.sh stdlib_march`). Expected: fail, then pass.
- [ ] **Step 3: Commit.** `fix: Decimal handles scales to 18 and reports overflow from parse`

### Task 7: `BigInt.from_int` of the minimum Int

Todo: `bigint-from-int-min-panics`.

**Files:** Modify `stdlib/bigint.march:325`. Test `test/stdlib/test_bigint.march`.

- [ ] **Step 1: Write the tests.** `BigInt.to_string(BigInt.from_int(...))` of the minimum Int is `"-4611686018427387904"`, and adding the maximum Int plus 1 gives zero.
- [ ] **Step 2: Implement.** For negative `n`, split off limbs with `int_mod` / `int_div` on the negative value and negate each limb, so `n` itself is never negated.
- [ ] **Step 3: Run and commit.** `fix: BigInt.from_int accepts the minimum Int`

### Task 8: `Stats` precision and quantile

Todos: `stats-covariance-correlation-cancellation`, `stats-quantile-closest-observation-off-by-one`.

**Files:** Modify `stdlib/stats.march:304`, `:640-745`. Test `test/stdlib/test_stats.march`.

**Interfaces:** Produces `pfn co_moments(xs, ys) : (Float, Float, Float, Float, Float)` = (mean x, mean y, Sxx, Syy, Sxy), used by `covariance`, `correlation` and `linear_regression`.

**Decisions:** Use Welford's online update, not subtract-the-mean: for a constant list every delta is exactly 0.0, so the zero-variance panics still fire. Clamp `correlation` to [-1, 1]. Quantile index is `round_half_to_even(n * q) - 1`, clamped to the list.

- [ ] **Step 1: Write the tests.** With the todo's `xs` and `ys`: the covariance, correlation and regression values the todo expects. `correlation([0.1, 0.7], [0.3, 0.9]) <= 1.0`. `correlation([0.1, 0.1, 0.1], [1.0, 2.0, 3.0])` panics. `ClosestObservation` at 0.5 is 2.0 for 1..4 and 2.0 for 1..5; at 0.0 and 1.0 it is the minimum and maximum.
- [ ] **Step 2: Run, implement, rerun.** Keep the existing doctests exact (`== -1.0`, `== (2.0, 1.0)`).
- [ ] **Step 3: Commit.** `fix: Stats covariance, correlation and regression keep precision; quantile type 3`

### Task 9: `DateTime` edges

Todos: `datetime-year-zero-and-negative-years`, `datetime-parse-accepts-signs-in-digit-fields`, `datetime-local-format-percent-escape`. Needs Task 2.

**Files:** Modify `stdlib/datetime.march:57` (`leap_count`), `:63` (`year_to_days`), `:103` (`pad_int`), `:112` (`parse_digits`), `:770-790` (`local_format`). Test `test/stdlib/test_datetime.march`.

**Decisions:**
- Make the proleptic calendar consistent instead of rejecting years below 1. `leap_count` uses `int_div_floor`, and `year_to_days` calls it for every year. Check: year 0 then has 366 days, as `is_leap(0)` says.
- `pad_int` writes the sign first, then pads the digits: year -1 is `-0001`.
- `parse_digits` requires all `n` bytes to be 48-57.
- `local_format` expands the zone directives in the same left-to-right pass as the others. Split the formatter out of `format` as a private `format_with` that takes an optional zone; `format` passes `None` and keeps leaving `%z` as it does today.

- [ ] **Step 1: Write the tests.** The todo's year-0 cases with their expected values; `to_timestamp(from_timestamp(t)) == t` for `t` in -62135596801, -62167219201 and 0; each malformed date in the todo is `Err`; for a local time in PST, `"%%Y %%z %%Z %%:z"` formats as `"%Y %z %Z %:z"` and `"%z %Z %:z"` as `"-0800 PST -08:00"`.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: DateTime years below 1, digit fields and %% in local_format`

### Task 10: TOML trailing comments

Todo: `toml-trailing-comment-eats-newline`.

**Files:** Modify `stdlib/toml.march:183` (`skip_ws_inline`). Test `test/stdlib/test_toml.march`.

**Decisions:** Skip to, but not past, the newline. The other comment caller (`parse_document`, line 996) does want to pass it; leave that one.

- [ ] **Step 1: Write the tests.** The todo's inputs, plus `a = 1 # c\r\nb = 2`, a comment ending the file, and comments inside a multi-line array.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: Toml.parse accepts a comment after a value`

### Task 11: TOML numbers

Todo: `toml-number-parsing-overflow-and-exponents`. Needs Task 2.

**Files:** Modify `stdlib/toml.march:423-485`. Test `test/stdlib/test_toml.march`.

**Decisions:** Delete `digits_to_int`. Ints go through `string_to_int(sign ++ digits)`, which also makes the minimum Int work; `None` is `Err("integer out of range")`. Floats are built from the digit text, never from a converted Int. `e` and `E` share one branch with an optional sign. An empty exponent or an empty fraction is an `Err`. Accept `+nan`.

- [ ] **Step 1: Write the tests.** `Err`: `9223372036854775807`, `1e`, `1e+`, `1.5e`, `1.`. `TInt`: `-4611686018427387904`. `TFloat`: `10000000000000000000.5`, `1E-2` (0.01), `1E+2` (100.0), `-0.0`, `+nan`.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: Toml.parse returns an error for numbers out of range and bad exponents`

### Task 12: TOML arrays of tables

Todo: `toml-array-of-tables-loses-data`.

**Files:** Modify `stdlib/toml.march:870-945` (`get_at_path`, `ensure_table_at_path`, `append_aot`, `update_last_aot`) and their caller near `:962`. Test `test/stdlib/test_toml.march`.

**Interfaces:** Produces `pfn descend_aot(v) : Option((pairs, rebuild))`, where a `TTable` gives its own pairs and a `TArray` whose last element is a `TTable` gives that element's pairs, with `rebuild` putting changed pairs back in place.

**Decisions:** All four functions step through intermediate keys with that one helper. Any other existing value is the conflict marker, never `Nil`. `append_aot` can now return a marker, so its caller must check `is_err_marker`. Appending `[[a]]` to an inline array of tables stays accepted: the value tree cannot tell them apart.

- [ ] **Step 1: Write the tests.** The todo's nested input gives `a` as two tables, each with its own `n` and one-element `b`. `[[a]]`, `x=1`, `[a.b]`, `y=2` on separate lines gives `a = [{x=1, b={y=2}}]`. `[a]`, `x=1`, `[[a]]` is `Err`. Add the TOML spec's fruit/variety example.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: Toml.parse keeps every element of nested arrays of tables`

### Task 13: TOML and YAML write floats that read back exactly

Todo: `toml-yaml-float-to-string-does-not-round-trip`. Needs Task 2 (`.inf`, `.nan`).

**Files:** Modify `stdlib/toml.march:1078`, `stdlib/yaml.march:1208`. Test `test/stdlib/test_toml.march`, `test/stdlib/test_yaml.march`.

**Decisions:** Use the shortest round-trip writer `Json` already has (`json_number_string`, `stdlib/json.march:666`), and append `.0` when the text has neither `.` nor `e`, so a whole float does not come back as an Int. Handle first: NaN and infinities (TOML `nan`, `inf`, `-inf`; YAML `.nan`, `.inf`, `-.inf`) and negative zero (`-0.0`).

- [ ] **Step 1: Write the tests.** A property over special floats and `Gen.float(-1.0e9, 1.0e9)`: parsing the written text gives the same value and the same constructor, NaN compared with `float_is_nan`. Exact text: `0.1 + 0.2` is `0.30000000000000004`, `2.0` is `2.0`.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: Toml and Yaml floats round-trip`

### Task 14: YAML leftover content

Todo: `yaml-parse-drops-trailing-content`.

**Files:** Modify `stdlib/yaml.march:753` (`block_map`), the block-sequence item parser, `:978` (`parse`). Test `test/stdlib/test_yaml.march`.

**Decisions:**
- Add support first, then the error. A `- ` at the mapping's own column right after `key:` starts that key's sequence. `- - 1` nests.
- After the top-level value, skip blank lines and comments. If input remains, return a `YamlError` saying "unexpected content after the document", with its line and column.
- A `...` line ends the document. A second `---` is an `Err` saying that multiple documents are not supported.

- [ ] **Step 1: Write the tests.** `a:\n- 1\n- 2` is `YMap([("a", YSeq([YInt(1), YInt(2)]))])`, and again with `b: 3` after it; `- - 1\n  - 2\n- 3` is a nested sequence then 3; `a: 1\n  b: 2`, `  a: 1\nb: 2`, `a: [1, 2]]` and `a: 'x' y` are `Err`; `a: 1\n\n# c\n` and `a: 1\n...\n` are `Ok`; two documents are `Err`.
- [ ] **Step 2: Run, implement, rerun.**
- [ ] **Step 3: Check nothing real broke.** Parse every `.yml` / `.yaml` file tracked in the repo before and after. Any file that goes from `Ok` to `Err` must have been losing data.
- [ ] **Step 4: Commit.** `fix: Yaml.parse keeps key-indent sequences and rejects leftover content`

### Task 15: XML references, trailing nodes and depth

Todos: `xml-character-references-become-question-marks`, `xml-to-string-stack-overflow-on-deep-documents`.

**Files:** Modify `stdlib/xml.march:260` (`parse_entity_at`), `:468` (`xml_loop`), `:678` (`parse`). Test `test/stdlib/test_xml.march`.

**Decisions:** Decode `&#N;` and `&#xH;` to UTF-8, reusing the encoder in `stdlib/string.march` if it has one. Surrogates, 0, values above 0x10FFFF, non-digits and unknown names are `Err`; cap digits before converting so a long reference cannot overflow. Allow comments, processing instructions and whitespace after the root. Nesting beyond 512 levels is `Err`, the same limit and wording as `Json`. `to_string` stays recursive.

- [ ] **Step 1: Write the tests.** `&#65;&#x42;` is `"AB"`, `it&#39;s` works in an attribute, `&#128512;` is the emoji; `&nbsp;`, `&lambda;`, `&#zz;`, `&#0;`, `&#xD800;` and a 100-digit reference are `Err`; a trailing comment and a trailing processing instruction are `Ok`; depth 512 round-trips and 513 is `Err`.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: Xml decodes character references and limits nesting`

### Task 16: Regex classes and UTF-8

Todo: `regex-class-escapes-and-utf8`.

**Files:** Modify `stdlib/regex.march:69-85` (types), `:604-660` (class and atom parsing), and the matching loops. Test `test/stdlib/test_regex.march`.

**Interfaces:** Produces `ptype ClassPart = CPRange(Int, Int) | CPNotDigit | CPNotWord | CPNotSpace`; `RAClass(Bool, List(ClassPart))` and `RALit(Int)` now hold codepoints; `pfn next_cp(s, i) : (Int, Int)` gives the codepoint at `i` and its width, or the raw byte and 1 where the bytes are not valid UTF-8.

**Decisions:** Two commits, because the second touches every matching loop. Positions and captures stay byte offsets. `\d`, `\w` and `\s` stay ASCII-only. Case-insensitive matching stays ASCII-only.

- [ ] **Step 1: Write the class tests.** The todo's examples, plus `[\\D]+` on `"12ab"` giving `"ab"`, `[\\w-]+` and `[\\]]`. Run, implement, rerun, commit `fix: Regex class escapes inside brackets`.
- [ ] **Step 2: Write the UTF-8 tests.** `é+` on `"ééé"`, `find_all(".", "é")` is `["é"]`, `replace_all("[^a]", "_", "aéa")` is `"a_a"`, `[à-é]` matches `"ç"`. Run, implement, rerun.
- [ ] **Step 3: Check speed.** Time a 1 MB ASCII `find_all` compiled before and after; keep a byte fast path below 128 if it is more than 10% slower.
- [ ] **Step 4: Commit.** `fix: Regex matches whole UTF-8 characters`

### Task 17: `Path.strip_extension` and `Uri.parse`

Todos: `path-strip-extension-corrupts-paths`, `uri-parse-ipv6-and-negative-port`. Needs Task 2.

**Files:** Modify `stdlib/path.march:169`, `stdlib/uri.march:238-246`. Test `test/stdlib/test_path.march`, `test/stdlib/test_uri.march`.

**Decisions:**
- `strip_extension` returns the path unchanged when `Path.extension(path)` is `""` or the basename is `..`; otherwise it cuts the last `len(ext) + 1` bytes off the path itself, so it never rebuilds the directory part.
- An authority that starts with `[` takes its host up to and including `]`, and an optional `:port` after it. A port is digits only, 0 to 65535; anything else keeps today's fallback of the whole authority as the host.

- [ ] **Step 1: Write the tests.** `strip_extension` of `/a.txt`, `..`, `a/..`, `a.`, `./a.txt`, `a.b/c`, `.bashrc` is `/a`, `..`, `a/..`, `a.`, `./a`, `a.b/c`, `.bashrc`. `http://[::1]:8080/x` has host `[::1]` and port 8080, and `to_string` gives it back; `http://[::1]/` has no port; `-80`, `+80` and `70000` are not ports.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: Path.strip_extension and Uri ports and IPv6 hosts`

### Task 18: Partial application of a Float callback

Todo: `partial-application-float-result-corrupts-closure`.

**Files:** Modify `lib/tir/llvm_emit_call.ml` (`emit_callptr_closure`, the `ret_tir` match). Test `test/native/curried_float_callback.march` (parity fixture).

**Decisions:** When a callee of type `TFn(ps, ret)` gets fewer arguments than it has parameters, and at least one, the result type is `TFn(remaining ps, ret)`. Put that arm right after the exact-arity arm, so the fallback to the enclosing function's return type is never reached for it. Leave the type flattening in `lower_types.ml` alone: its module comment rules a change there out of scope.

- [ ] **Step 1: Write the fixture.** The todo's three calls; `Hamt.fold` with a Float accumulator; a user `myfold(xs, zero, f : b -> a -> b)`; a three-argument curried callback applied one argument at a time, returning Float; the same with Int and String.
- [ ] **Step 2: Run it.** Expected: compiled Float rows are wrong, all others right.
- [ ] **Step 3: Implement, rerun.** Expected: all three backends match.
- [ ] **Step 4: Check references.** Run the fixture with `MARCH_SANITIZE=1`, then fold 1,000,000 floats and check with `--rc-trace` that nothing stays live per element.
- [ ] **Step 5: Run** `scripts/oracle-base.sh ir`. Expected: only fixtures that partially apply a function value change.
- [ ] **Step 6: Commit.** `fix: partially applied callbacks returning Float no longer corrupt the closure`

### Task 19: `Some(None)` with an unknown inner type

Todo: `some-none-with-unknown-inner-type-segfaults`.

**Files:** Modify `lib/tir/kind.ml:423` (`niche_payload_ok`). Test `test/native/nested_option_unknown_inner.march` (parity fixture).

**Decisions:** Confirm first. A niche-shaped type applied to a `TVar` is not a safe niche payload, because its own values use the null encoding. Add that arm beside the existing one for a niche-shaped type with no arguments. Both `repr_of` and the encode and decode sites ask this function, so they should change together.

- [ ] **Step 1: Write the fixture.** `Option.is_some`, `is_none`, `to_list`, `unwrap_or` and `zip` on `Some(None)`; `is_some(Some(Some(None)))`; `Array.get(Array.from_list([Some(None)]), 0)`; and each again with the inner type pinned to `Option(Int)` and to `Option(Float)`.
- [ ] **Step 2: Run, implement, rerun.** Expected: compiled SIGSEGV first, then a match with the interpreter.
- [ ] **Step 3: Audit the layouts.** Run the codegen suite with `MARCH_REPR_AUDIT` on (see `Llvm_ctx.repr_audit_record`) and fix any site that disagrees.
- [ ] **Step 4: Run** `scripts/oracle-base.sh ir` and `scripts/run-tests.sh compiler codegen stdlib`. Read every IR difference.
- [ ] **Step 5: Commit.** `fix: Some(None) no longer crashes when the inner type is unknown`

### Task 20: `RingBuf` results and capacity

Todos: `ringbuf-option-results-wrong-layout`, `ringbuf-make-huge-capacity-corrupts-memory`.

**Files:** Modify `lib/tir/llvm_emit.ml` (beside `emit_vault_opt_reencode`, line 953), `runtime/march_runtime.c` (`ring_buf_make`), the interpreter's `ring_buf_make`. Test `test/native/ringbuf_elements.march` (parity fixture, no JS: the target has no RingBuf).

**Decisions:**
- Keep the runtime's null encoding and convert at the call site, as `Vault` does. For `ring_buf_pop`, `ring_buf_get`, `ring_buf_peek_oldest` and `ring_buf_peek_newest`, load field 0 of the returned pair, pass it through `emit_vault_opt_reencode` with the concrete `Option(a)`, and store it back. The pair is always fresh, so writing to it is safe.
- `None` and `Some(None)` are both 0 in the runtime's encoding when the stored element is itself a raw null. Confirm first what a pushed `None` is stored as. If it is null, the runtime must also report presence, so add a C entry point that returns the boxed form directly and use it for payloads the null encoding cannot hold.
- Capacity is refused with one message in both modes when `sizeof(march_ring) + cap * 8` does not fit in `size_t`. Follow the wording of NativeArray's "array too large" guard.

- [ ] **Step 1: Write the fixture.** For each element type (Int, Float, `Option(Int)`, `Option(Float)`, Unit, `Shape = Dot | Circle(Int)`, String, List): push two, including `None`, `()` and `Dot`; then `peek_oldest`, `peek_newest`, `get(0)`, `get(9)`, pop three times, and `match` on each result.
- [ ] **Step 2: Run, implement, rerun.** Then run it with `MARCH_SANITIZE=1`.
- [ ] **Step 3: Test capacity.** `RingBuf.make` of 2^61 and of the maximum Int exits with the message, in both modes.
- [ ] **Step 4: Commit.** `fix: RingBuf returns correct Options for every element type and refuses impossible capacities`

### Task 21: `==` on long lists

Todo: `eq-on-long-lists-overflows-stack`.

**Files:** Modify `lib/tir/llvm_eq.ml` (`ensure_adt_eq_fn`, boxed arm), `runtime/march_runtime.mjs:1149` (`march_deep_eq`). Test `test/native/eq_long_list.march` (parity fixture).

**Decisions:** When a constructor's last field has the type being compared, branch back to the top of the function with the two tails instead of calling. Use a loop, not `musttail`, which the wasm target may not support. Do the same for the last field in JS. Deep recursion through any other field, such as the left side of a tree, stays as it is.

- [ ] **Step 1: Write the fixture.** Two 1,000,000-element `List(Int)` that are equal; that differ only in the last element; that differ in length by one. The same for `List(String)`, and for a user `type L = E | C(Int, L)`.
- [ ] **Step 2: Run, implement, rerun.** Expected: compiled and JS overflow first, then all three match.
- [ ] **Step 3: Run** `bench/list_ops.march` compiled before and after, and `scripts/run-tests.sh codegen`.
- [ ] **Step 4: Commit.** `fix: == on long lists runs in constant stack`

### Task 22: Hashing

Todos: `hash-missing-for-containers`, `hash-negative-zero-differs-from-zero`.

**Files:** Modify `stdlib/prelude.march` (beside the tuple `Show` impls), `lib/typecheck/typecheck_builtins.ml` (`builtin_impls`), `lib/tir/lower.ml` (`hash_specs`), `stdlib/map.march`, `stdlib/hash_map.march`, `stdlib/enum.march`, the four Float hash copies named in the todo. Test `test/native/hash_containers.march` (parity fixture), `test/stdlib/test_enum.march`.

**Decisions:**
- Add `Hash` for Unit, Atom, `List`, `Option`, `Result` and 2- to 5-tuples, each `when Hash` of its parts. Combine as `derive Hash` does: `int_wrapping_add(int_wrapping_mul(acc, 31), hash(x))`. The list impl is a tail-recursive loop.
- Atom hashes its name with the string hash, so every backend agrees.
- Float hashing turns `-0.0` into `0.0` first. All other Float hashes stay the same.
- Add `when Hash(k)` to the `Map`, `HashMap` and `Enum` functions that hash. A key type with no `Hash` then fails at `--check` with a clear message instead of at `--compile`. This rejects programs that today only run interpreted, so say so in the changelog.
- Fix JS printing `-0.0` as `0.` in the same commit.

- [ ] **Step 1: Write the fixture.** `Map`, `HashMap`, `Enum.uniq`, `uniq_by` and `frequencies` with keys of `(Int, Int)`, `List(Int)`, `Option(Int)`, Atom and Unit; the hash values themselves printed, so the backends must agree; `hash(0.0) == hash(-0.0)`; `Enum.uniq([0.0, -0.0])` has one element; `hash` of a 1,000,000-element list.
- [ ] **Step 2: Add a reject case** to `test/errors/`: a `HashMap` keyed by a type with no `Hash`.
- [ ] **Step 3: Run, implement, rerun.** Then `scripts/run-tests.sh` in full, since `Map` is used everywhere, and time a compile of `bench/list_ops.march` before and after.
- [ ] **Step 4: Commit.** `fix: tuples, lists, options and atoms work as Map and HashMap keys when compiled`

### Task 23: `Hamt.remove` and colliding keys

Todo: `hamt-remove-loses-colliding-key`.

**Files:** Modify `stdlib/hamt.march:230`, `:293`, `:345`. Test `test/stdlib/test_hamt.march`.

**Decisions:** Compare leaves with `same_path(lh, h)` instead of `lh == h`, as buckets already do. `eq` still tells the keys apart, so a leaf carrying its old bucket's hash is found. `Map` and `HashMap` mask their hashes and need no change.

- [ ] **Step 1: Write the tests.** The todo's sequence, also removing the other key and starting from three colliding keys; and a property that runs random insert, remove and get over the keys 0, 1, 2^61, 2^61 + 1 and -1 with an identity hash, against an association list, checking `size` each step.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: Hamt.remove keeps colliding keys reachable`

### Task 24: `List` and `Range` near the Int limits

Todo: `list-and-range-panic-near-int-limits`.

**Files:** Modify `stdlib/list.march:91`, `:130`, `:264`, `stdlib/range.march:91-180` and `each`. Test `test/stdlib/test_list.march`, `test/stdlib/test_range.march`.

**Decisions:**
- `nth_opt` returns `None` at once when `n < 0`.
- `range` returns `Nil` when `start >= stop`, and otherwise stops after consing `start`.
- Stepping loops (`range_step`, `Range.to_list`, `Range.each`) stop after element `i` when `i + step` would not fit: `i > int_max_value() - step` for a positive step, `i < int_min_value() - step` for a negative one.
- `contains` compares `int_mod_euclid` of `n` and `start` by the step, after the bounds check, so nothing is subtracted.
- `is_empty` compares the bounds only. `first` uses `is_empty`. `last` is `e - int_mod_euclid(int_mod_euclid(e, step) - int_mod_euclid(start, step), step)` with `e = stop - 1` for a positive step, and the mirror image for a negative one.
- `size` divides before adding: `(stop - start - 1) / step + 1`. It still panics when the answer does not fit in an Int.

- [ ] **Step 1: Write the tests.** Every row of the todo's table, its mirror with a negative step, and a property that `contains`, `size`, `first`, `last` and `is_empty` agree with `to_list` for starts and stops in -20..20 and steps in -5..5 except 0.
- [ ] **Step 2: Run, implement, rerun, commit.** `fix: List and Range work up to the Int limits`

### Task 25: Keep the fuzzers

**Files:** Create `test/stdlib/test_fuzz_formats.march`, `test_fuzz_collections.march`, `test_fuzz_numeric.march`, `test_fuzz_distributed.march`. Modify `scripts/affected.sh` if the new files match no rule.

**Decisions:** Port the passing properties from the fuzzing run (round trips, algebraic laws, model checks, malformed input), now including the cases fixed above. The fuzzing harnesses were scratch files, so rewrite them from the todos and progress entries if they are gone. Use 100 runs each, no fixed seed. Each file must take under 10 s in `stdlib_march`.

- [x] **Step 1: Write the files.** Add one property that is false on purpose, see it fail, then remove it.
- [x] **Step 2: Run** `scripts/run-tests.sh stdlib_march` three times. Expected: no flakes.
- [x] **Step 3: Commit.** `test: property tests from the stdlib fuzzing pass`

Done (2026-12-19). PR #1578 landed seven files (`test_fuzz_formats`, `_text`, `_collections`,
`_numeric`, `_stats`, `_datetime`, `_distributed`; split for time, collections and distributed
also run compiled from `test/dune`). The follow-up adds `test_fuzz_yaml.march` (block scalars,
`.inf`/`.nan` spellings), `test_fuzz_encodings.march` (Toml leading zeros, Base64, Csv), Set to
the collections model and Int/Float text to the numeric file. `scripts/affected.sh` already maps
`test/stdlib/*` to `stdlib_march`.
