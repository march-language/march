#!/usr/bin/env python3
"""core_closure.py LL PROV.tsv CLASSES2.tsv
Which functions would a stdlib-only compile produce?  Roots: stdlib functions
with no mono() in their derivation chain (monomorphic source functions).
Core = everything statically reachable from the roots in the .ll call graph.
Reports function count and IR bytes for: core (monomorphic), core
(specialisations/glue the stdlib itself demands), per-program stdlib-derived,
user."""
import re, sys, collections
sys.path.insert(0, __import__("os").path.dirname(__file__))
from split_ll import parse_ll
ll, provp, clsp = sys.argv[1:4]
prov = {}
for l in open(provp):
    p = l.rstrip("\n").split("\t"); prov[p[0]] = p
cls = {l.split("\t")[0]: l.rstrip("\n").split("\t")[1] for l in open(clsp)}
fns = {it[1]: "\n".join(it[3]) for it in parse_ll(ll) if it[0] == "fn"}
REF = re.compile(r'@("(?:[^"\\]|\\.)*"|[-a-zA-Z$._0-9]+)')
refs = {n: {m.strip('"') for m in REF.findall(t)} & fns.keys() - {n} for n, t in fns.items()}
def has_mono(n):
    seen = set(); p = prov.get(n)
    while p and n not in seen:
        seen.add(n)
        if "mono(" in p[3]: return True
        n = p[2] if p[2] != "-" else None; p = prov.get(n) if n else None
    return False
GLUE = ("__drop$", "$clodrop$", "$actordrop$", "__march_eq_")
def is_glue(n): return n.startswith(GLUE) or n.endswith("$clo_wrap")
roots = [n for n in fns if cls.get(n) == "stdlib" and n in prov and not has_mono(n) and not is_glue(n)]
core = set(); stack = list(roots)
while stack:
    n = stack.pop()
    if n in core: continue
    core.add(n); stack.extend(refs[n] - core)
# closure drop glue is referenced through the drop-pairs table, not by calls:
# it belongs with its closure's apply function.
for n in list(fns):
    if n.startswith("$clodrop$$Clo_") and n not in core:
        m = re.match(r"\$clodrop\$\$Clo_(.*)\$(\d+_.*)$", n)
        if m and (m.group(1) + "$apply$" + m.group(2)) in core:
            core.add(n)
agg = collections.defaultdict(lambda: [0, 0])
for n, t in fns.items():
    if n in core:
        k = "core: monomorphic stdlib" if n in set(roots) else \
            ("core: specialisation/glue the stdlib itself demands" if cls.get(n) == "stdlib" else
             "core: reached from stdlib but classified user (owned clones, hostless lambdas)")
    elif cls.get(n) == "stdlib":
        k = "per-program: stdlib-derived, demanded only by user code"
    else:
        k = "per-program: user and shared"
    agg[k][0] += 1; agg[k][1] += len(t)
tot = sum(v[1] for v in agg.values())
for k, (c, b) in sorted(agg.items()):
    print("%-78s %5d fns %6.2f MB %5.1f%%" % (k, c, b / 1e6, 100 * b / tot))
if len(sys.argv) > 4:
    for n in sorted(n for n in fns if n not in core and cls.get(n) == "stdlib")[:int(sys.argv[4])]: print("   ", n[:120])
