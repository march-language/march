#!/usr/bin/env python3
"""SCRATCH, NOT FOR MERGING.  The per-pass table of the S2 report.
reuse_table.py OUTDIR EDIT : same.probe, EDIT.probe (digest), EDIT.t*.probe (time),
handler.ch*.probe (chained-key cost)."""
import sys, re, glob, collections, statistics as st
D, E = sys.argv[1], sys.argv[2]
G = [('erase proofs and ghost code', r'erase'), ('lower', r'lower$'), ('dependency grants (auth.*)', r'auth\.'),
     ('trmc', r'trmc'), ('dce-pre-mono', r'dce-pre-mono'), ('mono, tvar-canon', r'mono|tvar'), ('html-dps', r'html-dps'),
     ('fusion', r'fusion$|nativearr'), ('defun', r'defun'), ('dce-early', r'dce-early'), ('portable', r'portable'),
     ('hof-spec', r'hof'), ('small pre-Perceus passes', r'known-call-pre|beta|join-points-pre|simplify-pre'),
     ('borrow inference', r'borrow'), ('perceus', r'perceus'), ('drop', r'drop'), ('escape', r'escape'),
     ('capability attribution', r'cap-'), ('opt: inline', r'opt\.inline'), ('opt: single-use-inline', r'opt\.single'),
     ('opt: dce', r'opt\.dce|dce-final'), ('opt: cprop, fold, simplify, the rest', r'opt\.|native-map|vectorize'),
     ('cas-hash, hash-tables', r'cas-hash|hash-tables')]
def group(p):
    for n, r in G:
        if re.match(r, p): return n
    return '?' + p
nr = lambda s: re.sub(r'^opt\d+\.', 'opt.', s)
def read(p, kinds):
    for l in open(p, errors='replace'):
        if l[0] in kinds: yield l.rstrip('\n').split('\t')
raw, nrm = set(), set()
for f in read(f'{D}/same.probe', 'F'): s = nr(f[1]); raw.add((s, f[4], f[5])); nrm.add((s, f[6], f[7]))
occ = collections.Counter(); hit = {}
for f in read(f'{D}/{E}.probe', 'F'):
    s = nr(f[1]); k = (f[1], f[2]); occ[k] += 1
    hit[k + (occ[k],)] = ((s, f[4], f[5]) in raw, (s, f[6], f[7]) in nrm)
runs = []
for p in sorted(glob.glob(f'{D}/{E}.t?.probe')):
    c = collections.defaultdict(lambda: [0.0]*4); occ = collections.Counter(); lost = 0
    for f in read(p, 'FP'):
        if f[0] == 'P': c[group(nr(f[1]))][0] += float(f[2])/1e3; continue
        k = (f[1], f[2]); occ[k] += 1; g = c[group(nr(f[1]).split('/')[0])]; t = float(f[3])/1e3
        g[1] += t; h = hit.get(k + (occ[k],)); lost += h is None
        if h: g[2] += t*h[0]; g[3] += t*h[1]
    runs.append(c)
    if lost: print('lost', lost, p)
cost = []
for p in sorted(glob.glob(f'{D}/handler.ch?.probe')):
    c = collections.Counter()
    for f in read(p, 'K'): c[group(nr(f[1]).split('/')[0])] += float(f[2])/1e3
    cost.append(c)
m = lambda v: st.median(v)
print(f'{E}: {len(runs)} timed runs, ms, medians [range]')
print('| pass | wall | per function | repeated, today\'s names | normalised | whole-program part | chained keys | left |')
print('|---|---|---|---|---|---|---|---|')
S = [[0.0]*4 for _ in runs]
for n, _ in G:
    v = [r[n] for r in runs]; w = [x[0] for x in v]; k = m([c[n] for c in cost])
    for i, x in enumerate(v):
        for j in range(4): S[i][j] += x[j]
    pf = m([x[1] for x in v]); rr = m([x[2] for x in v]); rn = m([x[3] for x in v]); wm = m(w)
    pc = lambda a: f'{100*a/pf:.1f}%' if pf else '-'
    print(f'| {n} | {wm:.0f} [{min(w):.0f}-{max(w):.0f}] | {pf:.0f} | {rr:.0f} ({pc(rr)}) | {pc(rn)} | {m([x[0]-x[1] for x in v]):.0f} | {k:.0f} | {rr-k:.0f} ({100*(rr-k)/wm:.0f}%) |')
kt = [sum(c.values()) for c in cost]
f = lambda v: f'{m(v):.0f} [{min(v):.0f}-{max(v):.0f}]'
print('| **total** |', f([s[0] for s in S]), '|', f([s[1] for s in S]), '|', f([s[2] for s in S]), '|', f([s[3] for s in S]), '|', f([s[0]-s[1] for s in S]), '|', f(kt), '|')
print('shares of wall, per run: repeated raw %s  normalised %s  whole-program %s' % tuple(
    ' '.join(f'{100*x:.1f}' for x in y) for y in ([s[2]/s[0] for s in S], [s[3]/s[0] for s in S], [1-s[1]/s[0] for s in S])))
