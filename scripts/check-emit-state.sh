#!/usr/bin/env bash
# Pin what LLVM emission of a unit can read besides its own functions.
#
# A split dev build leaves a unit out of emission when the object store has a
# record under the unit's PRE-EMIT KEY (lib/cas/unit_key.ml;
# specs/progress/2026-12-26-emit-skip.md).  That key is sound only while it
# covers every input of the unit's IR text.  The emitter context and the
# prepass record are covered by construction (Unit_key destructures both
# with no wildcard).  What is left is process state: module-level tables and
# switches the emitter reads directly, or through a function of another
# module.  This script pins that surface in scripts/emit-state.list:
#
#   state <file> <name> <class> <reason>
#       a module-level mutable value (`let x = ref ..`, `Hashtbl.create`,
#       `Buffer.create`, `lazy`, ...) of an EMITTER file, or of a module an
#       emitter file calls into.  <class> is
#         hashed    in Unit_key.process_parts (the name must occur in
#                   lib/cas/unit_key.ml)
#         traced    read through Emit_trace.note
#         own       per-unit or per-process bookkeeping that no unit's text
#                   depends on; the reason says why
#         not-read  not read while a unit is emitted; the reason says why
#       `state <file> * not-read <reason>` covers the rest of a module that
#       has a `calls` line: its state is reachable only through those calls.
#
#   calls <file> <name> ...
#       every value of that module an emitter file names.  The reason a
#       module's `*` line is true is that these, and only these, are called.
#
# It fails when an emitter file gains module-level state, names a value of
# another lib/tir module that is not listed, or a listed entry is gone.  The
# fix is never to edit the list alone: read what the new state or the new
# callee feeds into, then hash it (Unit_key.process_parts), trace it, or
# write down why emission does not read it.
#
# Limits, on purpose: one hop.  A listed callee that starts reading state its
# module already had is not seen here; MARCH_OBJECT_STORE_VERIFY=1 and the
# `emit-skip` test group (no two IR texts share a key) are the checks for
# that.
#
# Usage: scripts/check-emit-state.sh            # exit 1 on any difference
#        scripts/check-emit-state.sh --print    # the surface as found
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - "$@" <<'PY'
import glob, os, re, sys

TIR = 'lib/tir'
LIST = 'scripts/emit-state.list'

CHAR = re.compile(r"'(?:\\(?:[\\\"'ntbr ]|[0-9]{3}|x[0-9a-fA-F]{2}|o[0-7]{3})|[^\\'\n])'")
QUOTED = re.compile(r"\{([a-z_]*)\|")

def strip(src):
    """Comments (nested) and string literals to spaces, newlines kept.  As
    OCaml lexes them: a string or a character literal inside a comment is
    skipped as one, so a `*)` or a `"` in it does not end anything."""
    out, i, n, depth = [], 0, len(src), 0
    def blank(j):
        out.append(re.sub(r'[^\n]', ' ', src[i:j]))
        return j
    while i < n:
        c = src[i]
        if src.startswith('(*', i):
            depth += 1; i = blank(i + 2)
        elif depth and src.startswith('*)', i):
            depth -= 1; i = blank(i + 2)
        elif c == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == '\\' else 1
            i = blank(min(j + 1, n))
        elif c == "'" and CHAR.match(src, i):
            i = blank(CHAR.match(src, i).end())
        elif c == '{' and QUOTED.match(src, i):
            m = QUOTED.match(src, i)
            j = src.find('|' + m.group(1) + '}', m.end())
            i = blank(n if j < 0 else j + len(m.group(1)) + 2)
        elif depth:
            i = blank(i + 1)
        else:
            out.append(c); i += 1
    if depth:
        sys.exit('check-emit-state: an unclosed comment (the stripper lost its place)')
    return ''.join(out)

files = {os.path.basename(p): strip(open(p).read()) for p in glob.glob(TIR + '/*.ml')}

def is_emitter(f):
    if f in ('llvm_repl.ml', 'llvm_shared.ml', 'llvm_prepass.ml'):
        return False       # the REPL; the shared unit (always emitted); before the key
    return f.startswith('llvm_') or f == 'emit_trace.ml'

STATE = re.compile(
    r"^let\s+([a-z_][A-Za-z0-9_']*)\s*(?::[^=]*)?=\s*"
    r"(?:ref\b|Hashtbl\.create|Buffer\.create|lazy\b|Queue\.create|Stack\.create|Array\.make|Bytes\.create)",
    re.M)

def state_of(f):
    return sorted(set(STATE.findall(files[f])))

def module_file(mod):
    f = mod[0].lower() + mod[1:] + '.ml'
    return f if f in files else None

REF = re.compile(r"\b([A-Z][A-Za-z0-9_]*)\.([a-z_][A-Za-z0-9_']*)")
calls = {}
for f, text in files.items():
    if not is_emitter(f):
        continue
    for mod, name in REF.findall(text):
        g = module_file(mod)
        if g and not is_emitter(g):
            calls.setdefault(g, set()).add(name)

found_state = {}
for f in files:
    if is_emitter(f) or f in calls:
        for name in state_of(f):
            found_state[(f, name)] = True

if '--print' in sys.argv:
    for g in sorted(calls):
        print('calls', g, ' '.join(sorted(calls[g])))
    for (f, name) in sorted(found_state):
        print('state', f, name)
    sys.exit(0)

listed_state, listed_star, listed_calls = {}, {}, {}
problems = []
for ln, line in enumerate(open(LIST), 1):
    line = line.rstrip('\n')
    if not line.strip() or line.lstrip().startswith('#'):
        continue
    w = line.split()
    if w[0] == 'calls' and len(w) >= 2:
        listed_calls[w[1]] = set(w[2:])
    elif w[0] == 'state' and len(w) >= 5 and w[3] in ('hashed', 'traced', 'own', 'not-read'):
        if w[2] == '*':
            if w[3] != 'not-read':
                problems.append(f'{LIST}:{ln}: a `*` line can only be not-read')
            listed_star[w[1]] = ln
        else:
            listed_state[(w[1], w[2])] = (w[3], ln)
    else:
        problems.append(f'{LIST}:{ln}: cannot read this line (state <file> <name> <class> <reason> | calls <file> <name>...)')

unit_key = open('lib/cas/unit_key.ml').read()
for (f, name) in sorted(found_state):
    if (f, name) in listed_state:
        cls, ln = listed_state[(f, name)]
        if cls == 'hashed' and not re.search(r'\b' + re.escape(name) + r'\b', unit_key):
            problems.append(f'{LIST}:{ln}: {f} {name} is listed hashed, but lib/cas/unit_key.ml does not name it')
    elif f in listed_star and not is_emitter(f):
        pass
    else:
        problems.append(f'{TIR}/{f}: module-level state `{name}` is not in {LIST}: '
                        'is it an input of a unit\'s IR text? hash it, trace it, or say why not')
for (f, name), (cls, ln) in sorted(listed_state.items()):
    if (f, name) not in found_state:
        problems.append(f'{LIST}:{ln}: {f} {name} is listed, but no such module-level state is found')
for g in sorted(calls):
    want = listed_calls.get(g)
    if want is None:
        problems.append(f'{TIR}/{g}: the emitter calls into this module ({" ".join(sorted(calls[g]))}), '
                        f'which has no `calls` line in {LIST}')
        continue
    for name in sorted(calls[g] - want):
        problems.append(f'{TIR}/{g}: the emitter now names `{name}`, which is not on the module\'s `calls` line: '
                        'read what it reads, then list it')
    for name in sorted(want - calls[g]):
        problems.append(f'{LIST}: calls {g}: `{name}` is listed, but no emitter file names it any more')
for g in sorted(set(listed_calls) - set(calls)):
    problems.append(f'{LIST}: calls {g}: no emitter file names anything of this module any more')
for f in sorted(listed_star):
    if f not in calls:
        problems.append(f'{LIST}:{listed_star[f]}: a `*` line needs a `calls` line for {f}')

if problems:
    print('check-emit-state: the inputs of unit emission are not what scripts/emit-state.list says\n')
    for p in problems:
        print('  ' + p)
    print(f'\n{len(problems)} problem(s).  See the header of scripts/check-emit-state.sh.')
    sys.exit(1)
print(f'check-emit-state: OK ({len(found_state)} module-level values, '
      f'{sum(len(v) for v in calls.values())} names in {len(calls)} modules)')
PY
