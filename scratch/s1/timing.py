import subprocess,re,sys,statistics as st,collections
S='/tmp/claude-0/s/414901877777/scratchpad'; P=S+'/fp/'
f,old,new,n=sys.argv[1],sys.argv[2],sys.argv[3],int(sys.argv[4]); cfgs=sys.argv[5].split(',')
o=open(P+f).read(); assert old in o
C={'plain':{},'files':dict(S1_LOAD=S+'/st',S1_SAVE=S+'/st2'),'blob':dict(S1_LOAD=S+'/st',S1_MODE='blob')}
T={c:collections.defaultdict(list) for c in cfgs}; 
try:
    open(P+f,'w').write(o.replace(old,new,1))
    for i in range(n):
        for c in cfgs:
            subprocess.run([S+'/run.sh',S+'/tl','MARCH_TC_PROF=1']+[f'{k}={v}' for k,v in C[c].items()],cwd=S+'/fp')
            l=open(S+'/tl').read(); assert '[tclayer] hit' in l or 'built' in l
            if 'hit' not in l: print('not a hit',c); continue
            if c!='plain': assert 'checked 1' in l,l
            for a,b in re.findall(r'\[s1-time\] (.*) ([\d.]+)',l): T[c][a].append(float(b))
            for a,b in re.findall(r'section (.*) ([\d.]+)',l): T[c]['sec:'+a.strip()].append(float(b))
finally: open(P+f,'w').write(o)
print('##',f)
for c in cfgs:
    print('--',c)
    for k,v in T[c].items():
        if max(v)>=3: print(f'  {k:32s} n={len(v)} median {st.median(v):7.1f}  range {min(v):.1f}-{max(v):.1f}')
