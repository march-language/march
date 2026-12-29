import json,glob,collections as C,re,statistics as st,sys
S='/tmp/claude-0/s/414901877777/scratchpad'
N=int(sys.argv[1]) if len(sys.argv)>1 else 30
os=[json.load(open(f)) for f in sorted(glob.glob(S+'/out/*.json'))]
os=[o for o in os if o['i']<40]
bad=[(o['i'],o['c'],o.get('err_before'),o.get('err_after')) for o in os if o.get('fail') or o['err_before']!=o['err_after']]
print('excluded',bad)
q=[o for o in os if not o.get('fail') and o['err_before']==o['err_after']]
q=[o for o in q if any(isinstance(m['kind'],int) for m in o['mods'])][:N]
print('commits',len(q),q[0]['c'],q[-1]['c'], 'last idx',q[-1]['i'])
K={0:'0 comments/positions',1:'1 bodies only',2:'2 bodies + private fns',3:'3 imports/needs',4:'4 public declarations'}
t=C.defaultdict(lambda:[0,0,0]); parts=C.Counter(); lost=[]
for o in q:
    for m in o['mods']:
        if not isinstance(m['kind'],int): t[m['kind']][0]+=1; continue
        k=K[m['kind']]; t[k][0]+=1; t[k][1]+=m['same']; t[k][2]+=m['strict']
        if m['kind']<=2 and not m['same']: lost.append((o['c'],m['m'],m['kind'],m['parts'],m['diff']))
for k in sorted(t,key=str): print(k,t[k])
b=[sum(t[K[i]][j] for i in range(3)) for j in range(3)]; print('BODY',b,b[1]/b[0],b[2]/b[0])
for l in lost: print('  lost',l)
w=[o for o in q if not o['world']]; print('world changed',len(w),'of',len(q))
def body(o): return all(isinstance(m['kind'],int) and m['kind']<=2 or m['kind']=='unedited' for m in o['mods'])
for n,s in (('body-only commits',[o for o in q if body(o)]),('other commits',[o for o in q if not body(o)])):
    ch=[o['checked'] for o in s]; ed=[len([m for m in o['mods'] if m['kind']!='unedited']) for o in s]
    print(n,len(s),'groups checked',sorted(ch),'median',st.median(ch) if ch else 0,'edited',sorted(ed), 'no interface changed',sum(all(m.get('same') for m in o['mods']) for o in s))
print('unedited modules whose hash moved',sum(1 for o in q for m in o['mods'] if m['kind']=='unedited'))
print('ndiff',[(o['c'],o['ndiff']) for o in q if o['ndiff']],'hash disagree',[(o['c'],o['hash_disagree']) for o in q if o['hash_disagree']])
