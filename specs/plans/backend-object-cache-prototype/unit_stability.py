#!/usr/bin/env python3
"""unit_stability.py BASE.ll BASE.prov NEW.ll NEW.prov
Group every emitted function by the source file it comes from (provenance span,
following host and derivation chains), and report how many per-file "units"
change between two builds: byte-level, and after normalising locals, labels and
numbered globals (what per-unit counters would give)."""
import re, sys, collections
sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from split_ll import parse_ll
from why_diff import norm
def load_prov(p):
    d = {}
    for l in open(p):
        x = l.rstrip("\n").split("\t")
        if len(x) >= 5: d[x[0]] = x
    return d
def unit_of(n, prov, depth=0):
    p = prov.get(n)
    if not p or depth > 30: return None
    span, host, der = p[1], p[2], p[3]
    if span not in ("-", "<none>") and ":" in span:
        f = span.split(":")[0]
        if "/stdlib/" in f: return "stdlib/" + f.rsplit("/", 1)[1]
        m = re.search(r"/(fpm_deps2/[^/]+/lib/.*|fpm2_old/(?:lib|config)/.*)$", f)
        return m.group(1) if m else f
    src = host if host != "-" else None
    if not src and der != "-":
        m = re.match(r"(?:mono|clone|hof_spec|defun|join_point|inlined_from|fusion)\(([^\[,)]+)", der.split(";")[0])
        if m: src = m.group(1)
    return unit_of(src, prov, depth + 1) if src and src != n else None
def load(ll, provp):
    prov = load_prov(provp); units = collections.defaultdict(dict)
    for it in parse_ll(ll):
        if it[0] == "fn":
            units[unit_of(it[1], prov) or "(glue: no provenance)"][it[1]] = "\n".join(it[3])
    return units
a = load(sys.argv[1], sys.argv[2]); b = load(sys.argv[3], sys.argv[4])
allu = sorted(set(a) | set(b))
raw = real = member = 0; rows = []
for u in allu:
    fa, fb = a.get(u, {}), b.get(u, {})
    if set(fa) != set(fb): member += 1
    ch = [n for n in fa if n in fb and fa[n] != fb[n]]
    rl = [n for n in ch if norm(fa[n]) != norm(fb[n])]
    added = len(set(fb) - set(fa)); removed = len(set(fa) - set(fb))
    if ch or added or removed: raw += 1
    if rl or added or removed:
        real += 1; rows.append((len(rl) + added + removed, u, len(rl), added, removed, len(fa)))
print("units (source files with emitted code): %d; functions: %d" % (len(allu), sum(len(v) for v in a.values())))
print("units whose text changes at all: %d; after per-unit renumbering: %d (membership changed in %d)" % (raw, real, member))
for _, u, rl, ad, rm, n in sorted(rows, reverse=True)[:14]:
    print("  %-52s %3d real-changed, +%d -%d of %d fns" % (u[-52:], rl, ad, rm, n))
