#!/usr/bin/env bash
# Browser islands (wasm32-unknown-unknown) that use `~H` holes and Json.parse.
#
#   1. test/wasm/island.march, driven through the exports the island JS uses;
#   2. every program in PARITY prints the same bytes on wasm32 as natively:
#      test/native fixtures against their .expected file, test/wasm ones
#      against a native build of the same source.  The escapers are a security
#      boundary, and these are the native runtime's own golden tests for them;
#   3. an island that uses none of this stays small.
#
# Needs a built compiler (MARCH_BIN, default _build/default/bin/main.exe), Node,
# and a Clang with the wasm32 target and wasm-ld (MARCH_WASM_CLANG to choose).
# About a minute; MARCH_WASM_JOBS sets how many programs build at once.
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
march=${MARCH_BIN:-$root/_build/default/bin/main.exe}
[ -x "$march" ] || { echo "no compiler at $march (dune build bin/main.exe)" >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/home"
export HOME="$scratch/home" MARCH_RUNTIME_DIR="$root/runtime" MARCH_STDLIB="$root/stdlib"

# h_sigil_nested_iolist_shared is left out: it also looks at the shape of the
# IOList, which only the native html_render builds that way.
PARITY="
test/native/h_escape_ctx_builtin.march
test/native/h_css_url_context.march
test/native/h_sigil_adt_interp.march
test/native/h_sigil_concat_fusion.march
test/native/h_sigil_csrf_fragment.march
test/native/h_sigil_safe_collision.march
test/native/h_tag_hardening.march
test/native/h_trusted_context.march
test/native/h_render_stress.march
test/native/html_safe_raw.march
test/wasm/holes.march
test/wasm/json_parse.march
test/wasm/floats.march
"
ISLANDS="test/wasm/island.march test/wasm/counter.march test/wasm/deep.march"

cat > "$scratch/run.cjs" <<'JS'
// Run a wasm32 program's main and write what it prints to stdout.
const fs = require('node:fs');
let wasm;
const chunks = [];
const out = (data, len, newline) => {
  chunks.push(Buffer.from(new Uint8Array(wasm.memory.buffer, data, len)));
  if (newline) chunks.push(Buffer.from('\n'));
};
const program = new WebAssembly.Module(fs.readFileSync(process.argv[2]));
wasm = new WebAssembly.Instance(program, { test: { out } }).exports;
let failed = null;
try { wasm._start(); } catch (err) { failed = err; }
fs.writeFileSync(process.argv[3], Buffer.concat(chunks));
if (failed) { console.error(failed.stack); process.exit(1); }
JS

# One program, in its own directory, under a HOME that only this run uses.
one() {
    local src=$1 name dir
    name=$(basename "$src" .march)
    dir=$scratch/$name
    mkdir -p "$dir"
    cp "$root/$src" "$dir/"
    cd "$dir"
    case " $ISLANDS " in
        *" $src "*)
            "$march" --compile --target wasm32-unknown-unknown "$name.march" -o "$name.wasm" > log 2>&1 \
                || { cat log; return 1; }
            return ;;
    esac
    local expected=$root/${src%.march}.expected
    if [ ! -f "$expected" ]; then
        "$march" --compile "$name.march" -o native > log 2>&1 || { cat log; return 1; }
        ./native > native.out
        expected=native.out
    fi
    "$march" --compile --target wasm32-unknown-unknown --ffi-c "$root/test/wasm/bridge.c" \
        "$name.march" -o "$name.wasm" > log 2>&1 || { cat log; return 1; }
    node "$scratch/run.cjs" "$name.wasm" wasm.out || return 1
    [ -s "$expected" ] || { echo "the native program printed nothing"; return 1; }
    cmp -s "$expected" wasm.out || { diff -a "$expected" wasm.out | head -20; return 1; }
}
run_one() {
    # Not `if one`: errexit is off inside a tested function.
    set +e
    (set -e; one "$1") > "$scratch/$(basename "$1" .march).result" 2>&1
    local rc=$?
    if [ $rc -ne 0 ]; then
        echo "FAIL $1"
        sed 's/^/    /' "$scratch/$(basename "$1" .march).result" | cut -c1-300 | head -40
        return 1
    fi
    echo "ok   $1"
}
export -f one run_one
export root march scratch ISLANDS
cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
printf '%s\n' $PARITY $ISLANDS | xargs -P "${MARCH_WASM_JOBS:-$cpus}" -I{} bash -c 'run_one {}'

cat > "$scratch/islands.cjs" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const scratch = process.argv[2];

function load(name) {
  const bytes = fs.readFileSync(`${scratch}/${name}/${name}.wasm`);
  const program = new WebAssembly.Module(bytes);
  assert.deepEqual(WebAssembly.Module.imports(program), [], `${name} needs nothing from the host`);
  const wasm = new WebAssembly.Instance(program).exports;
  const toMarch = (text) => {
    const utf8 = Buffer.from(text);
    const data = wasm.march_alloc_export(BigInt(utf8.length + 1));
    new Uint8Array(wasm.memory.buffer).set(utf8, data);
    return wasm.march_string_lit_export(data, BigInt(utf8.length));
  };
  const toJs = (str) => Buffer.from(wasm.memory.buffer, wasm.march_island_string_data(str),
                                    wasm.march_island_string_length(str)).toString();
  return {
    size: bytes.length,
    update: (state, msg) => toJs(wasm.march_island_update(toMarch(state), toMarch(msg))),
    render: (state) => toJs(wasm.march_island_render_html(toMarch(state))),
  };
}

const island = load('island');
for (const [msg, want] of [
  ['{"tag":"More"}', '42|/a'],
  [' { "x" : [1, {"y": null}], "tag" : "Mor\\u0065" } ', '42|/a'],
  ['{"tag":"Go","to":"/b?c=\\"d\\""}', '41|/b?c="d"'],
  ['{"tag":"Go","to":"\\u003cscript\\u003e"}', '41|<script>'],
  ['{"tag":"Go","to":3}', '41|/a'],
  ['{"tag":"Less"}', '41|/a'],
  ['"More"', '41|/a'],
  ['{"tag":"More"', '41|/a'],
  ['{tag:"More"}', '41|/a'],
  ['', '41|/a'],
]) assert.equal(island.update('41|/a', msg), want, msg);

const page = (n, href, attr, text) => `<output>${n}</output><a href="${href}" title="${attr}"><b>${text}</b></a>`;
for (const [state, want] of [
  ['5|/a?b=1&c=2', page(5, '/a?b=1&amp;c=2', '/a?b=1&amp;c=2', '/a?b=1&amp;c=2')],
  ['1|javascript:alert(1)', page(1, 'about:invalid#zSoyz', 'javascript:alert(1)', 'javascript:alert(1)')],
  ['1| java\tscript:alert(1)', page(1, 'about:invalid#zSoyz', ' java\tscript:alert(1)', ' java\tscript:alert(1)')],
  ['1|<script>alert("x")</script>`', page(1, '&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&#96;',
    '&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&#96;', '&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;`')],
]) assert.equal(island.render(state), want, state);

// One instance keeps working: the counts and cached literals survive reuse.
let state = '0|/a';
for (let i = 0; i < 2000; i++) { state = island.update(state, '{"tag":"More"}'); island.render(state); }
assert.equal(state, '2000|/a');

const deep = load('deep');
for (const n of ['1', '512', '100000']) assert.equal(deep.render(n), 'ok', `${n} levels`);

const counter = load('counter');
assert.equal(counter.update('1', ''), '2');
assert.equal(counter.render('2'), '<output>2</output><button data-on-click="More">More</button>');
// 14.4 KB on 2026-12-27.  Above this, something every island links has grown.
assert.ok(counter.size < 17000, `a counter island is ${counter.size} bytes, limit 17000`);
console.log(`ok   islands update, render and escape (counter ${counter.size} bytes, island ${island.size} bytes)`);
JS
node "$scratch/islands.cjs" "$scratch"
echo "wasm32 islands passed"
