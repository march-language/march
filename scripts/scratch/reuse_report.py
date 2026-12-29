#!/usr/bin/env python3
"""SCRATCH, NOT FOR MERGING.  Compare two REUSE_PROBE=digest records.

reuse_report.py PREV.probe NEXT.probe [TIME.probe ...] [--diff N]

A row of NEXT repeats when PREV holds a row of the same step with the same
input.  Shares are of time: from the TIME records (REUSE_PROBE=time on NEXT's
source), median per row, or from NEXT itself without them.
"""
import sys, re, collections, statistics as st

def key(step):                       # an optimiser round is not part of the input
    return re.sub(r'^opt\d+\.', 'opt.', step)

def load(path):
    rows, passes, self_us = [], collections.OrderedDict(), 0.0
    for l in open(path, encoding='utf-8', errors='replace'):
        f = l.rstrip('\n').split('\t')
        if f[0] == 'F': rows.append((key(f[1]), f[2], float(f[3])) + tuple(f[4:]))
        elif f[0] == 'P':
            a = passes.setdefault(key(f[1]), [0.0, 0.0]); a[0] += float(f[2]); a[1] += float(f[3])
        elif f[0] == 'X': self_us = float(f[2])
    return rows, passes, self_us

def main():
    a = sys.argv[1:]; ndiff = 0
    if '--diff' in a: i = a.index('--diff'); ndiff = int(a[i+1]); del a[i:i+2]
    prev, _, _ = load(a[0]); nxt, npass, nself = load(a[1])
    times = [load(p) for p in a[2:]]
    # The digest run forces lazy tables a plain run may never build, so the
    # time records say which rows exist; digests are found by step, function
    # and occurrence.
    def occ(rows):
        c = collections.Counter(); out = []
        for r in rows: out.append((r[0], r[1], c[r[:2]])); c[r[:2]] += 1
        return out
    if times:
        dg = dict(zip(occ(nxt), nxt)); ts = [dict(zip(occ(t[0]), (r[2] for r in t[0]))) for t in times]
        ks = occ(times[0][0]); lost = [k for k in ks if k not in dg]
        if lost: print('rows with no digest:', len(lost), lost[:3])
        ks = [k for k in ks if k in dg]
        nxt = [dg[k] for k in ks]; us = [st.median(t[k] for t in ts if k in t) for k in ks]
    else: us = [r[2] for r in nxt]
    pt = {p: st.median(t[1][p][0] for t in times) if times else v[0] for p, v in npass.items()}
    raw = {}; nrm = {}; own = set()
    for r in prev:
        raw[(r[0], r[3], r[4])] = r[7]; nrm[(r[0], r[5], r[6])] = r[8]; own.add((r[0], r[3]))
    agg = collections.OrderedDict()
    bad_raw = collections.Counter(); bad_nrm = collections.Counter(); bad_ex = {}
    diffs = collections.defaultdict(list)
    for r, t in zip(nxt, us):
        g = agg.setdefault(r[0], [0, 0.0, 0, 0.0, 0, 0.0, 0.0, 0])
        g[0] += 1; g[1] += t; g[7] += int(r[9])
        k = (r[0], r[3], r[4]); kn = (r[0], r[5], r[6])
        if (r[0], r[3]) in own: g[6] += t
        if k in raw:
            g[2] += 1; g[3] += t
            if raw[k] != r[7]: bad_raw[r[0]] += 1; bad_ex.setdefault(r[0], r[1])
        else: diffs[r[0]].append((r[1], (r[0], r[3]) in own))
        if kn in nrm:
            g[4] += 1; g[5] += t
            if nrm[kn] != r[8]: bad_nrm[r[0]] += 1
    print('%-28s %7s %8s | %6s %6s | %6s | %6s' % ('step', 'fns', 'ms', 'raw%t', 'raw%n', 'nrm%t', 'own%t'))
    tot = [0.0]*4
    for s, g in agg.items():
        t = g[1] or 1e-9
        for i, x in enumerate((g[1], g[3], g[5], g[6])): tot[i] += x
        print('%-28s %7d %8.1f | %6.1f %6.1f | %6.1f | %6.1f' % (s, g[0], g[1]/1e3, 100*g[3]/t, 100*g[2]/g[0], 100*g[5]/t, 100*g[6]/t))
    allp = sum(pt.values()); mod = 0
    print('\n%-28s %8s %8s %8s   (module part = wall not inside a per-function row)' % ('pass', 'wall ms', 'per-fn', 'module'))
    fn_by = collections.Counter()
    for r, t in zip(nxt, us): fn_by[r[0].split('/')[0]] += t
    for p, w in pt.items():
        f = fn_by.get(p, 0.0); mod += w - f
        if w > 2000: print('%-28s %8.1f %8.1f %8.1f' % (p, w/1e3, f/1e3, (w-f)/1e3))
    print('\nall passes %.0f ms; per-function %.0f ms, of it repeated: raw %.0f, normalised %.0f, own body only (raw) %.0f; module part %.0f ms; instrument %.0f ms'
          % (allp/1e3, tot[0]/1e3, tot[1]/1e3, tot[2]/1e3, tot[3]/1e3, mod/1e3, nself/1e3))
    print('same input, other output (facts missing): raw %s  normalised %s' % (dict(bad_raw), dict(bad_nrm)))
    if bad_ex: print('  e.g.', bad_ex)
    if ndiff:
        for s, l in diffs.items():
            print('DIFF %s (%d, %d with same own body): %s' % (s, len(l), sum(o for _, o in l), ', '.join(n + ('*' if o else '') for n, o in l[:ndiff])))
main()
