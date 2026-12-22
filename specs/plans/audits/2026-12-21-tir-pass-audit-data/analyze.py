#!/usr/bin/env python3
# usage: analyze.py <prefix> ; reads runs/<prefix>-t*.err, prints per-window medians and shares
import sys,glob,re,statistics as st
S='$S'
pre=sys.argv[1]
runs=[]
for f in sorted(glob.glob(f'{S}/runs/{pre}-t*.err')):
    rows=[]
    for l in open(f,errors='replace'):
        m=re.match(r'\[audit\] (\S+) (\S+) (\S+) (\S+) (\S+)',l)
        if m: rows.append((m.group(5),float(m.group(1)),float(m.group(2)),float(m.group(3))))
    if rows and rows[-1][0]=='clang': runs.append((f,rows))
labels=[r[0] for r in runs[0][1]]
for f,rows in runs: assert [r[0] for r in rows]==labels,f
idx=open(f'{S}/runs/index.txt').read()
n=len(runs)
def med(i,k):
    return st.median([ (rows[i][k]-(rows[i-1][k] if i>0 else 0)) for f,rows in runs])
tir_lo=labels.index('typecheck')+1
if 'captures' in labels: tir_lo=labels.index('captures')+1
tir_hi=labels.index('a:pre-emit')
W=[med(i,1) for i in range(len(labels))]; C=[med(i,2) for i in range(len(labels))]; A=[med(i,3) for i in range(len(labels))]
C[0]=0  # cpu before first stamp is startup
totW=st.median([rows[-1][1] for f,rows in runs]); totC=st.median([rows[-1][2] for f,rows in runs])
tirC=sum(C[tir_lo:tir_hi+1]); tirW=sum(W[tir_lo:tir_hi+1])
print(f'# {pre}: {n} runs; median total wall {totW:.1f}s, cpu(compiler only) {totC:.1f}s; TIR window (lower..pre-emit) cpu {tirC:.2f}s wall {tirW:.2f}s')
for f,rows in runs:
    lab=f.split('/')[-1][:-4]
    la=[l for l in idx.splitlines() if l.startswith(lab+' ')]
    print('#  ',la[-1] if la else lab, f'wall={rows[-1][1]:.1f} cpu={rows[-1][2]:.1f}')
print('label\tcpu_s\twall_s\tcpu%TIR\twall%TIR\tcpu%compile\twall%compile\talloc_Mw')
for i,l in enumerate(labels):
    intir = tir_lo<=i<=tir_hi
    print(f'{l}\t{C[i]:.3f}\t{W[i]:.3f}\t{(100*C[i]/tirC if intir else float("nan")):.1f}\t{(100*W[i]/tirW if intir else float("nan")):.1f}\t{100*C[i]/totC:.1f}\t{100*W[i]/totW:.1f}\t{A[i]/1e6:.0f}')
