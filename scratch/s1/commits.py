import subprocess,os,sys,re,json
S='/tmp/claude-0/s/414901877777/scratchpad'
k,n=int(sys.argv[1]),int(sys.argv[2]); W=f'{S}/w{k}'; T=f'{S}/tmpw{k}'; os.makedirs(T,exist_ok=True); os.makedirs(S+'/out',exist_ok=True)
git=lambda *a: subprocess.run(['git','-C',W,*a],check=True,capture_output=True,text=True).stdout
def run(**e):
    r=subprocess.run([S+'/tc2.sh'],cwd=W,env={**os.environ,**{a:str(b) for a,b in e.items()}},capture_output=True,text=True)
    return r.stdout+r.stderr
def H(f):
    h,sk={},{}
    for l in open(f):
        x=l.rstrip('\n').split('\t')
        if x[0]=='SKEL': sk[x[1]]=x[2:]
        else: h[x[0]]=x[1:]
    return h,sk
def errs(f): return [l for l in open(f) if l.startswith('D error') and '/stdlib/' not in l.split(' ')[2]]
for i,c in enumerate(open(S+'/cand40.txt').read().split()):
    if i%n!=k or os.path.exists(f'{S}/out/{i:02d}.json'): continue
    o={'i':i,'c':c}
    git('checkout','-q','-f',c+'^'); subprocess.run(['rm','-rf',T+'/st']); 
    for f in ('ha','hb','hc','sa','sb','sc'): 
        if os.path.exists(f'{T}/{f}'): os.remove(f'{T}/{f}')
    l=run(S1_SAVE=T+'/st',S1_HASHES=T+'/ha',S1_SKELETON=1,S1_SUMMARY=T+'/sa')
    try:
        o['err_before']=len(errs(T+'/sa')); ha,ska=H(T+'/ha')
        git('checkout','-q','-f',c)
        l=run(S1_HASHES=T+'/hb',S1_SKELETON=1,S1_SUMMARY=T+'/sb')
        o['err_after']=len(errs(T+'/sb')); hb,skb=H(T+'/hb')
        l=run(S1_LOAD=T+'/st',S1_HASHES=T+'/hc',S1_SUMMARY=T+'/sc'); hc,_=H(T+'/hc')
        m=re.search(r'groups reused (\d+), checked (\d+)',l); o['reused'],o['checked']=int(m[1]),int(m[2])
        o['why']=re.findall(r'\[s1\] recheck (\S+) \((.*)\)',l)
        o['times']=dict(re.findall(r'\[s1-time\] (.*) ([\d.]+)',l))
        d=subprocess.run(['diff',T+'/sb',T+'/sc'],capture_output=True,text=True).stdout.splitlines()
        o['diff']=[x[:400] for x in d if x[:1] in '<>'][:40]; o['ndiff']=len([x for x in d if x[:1] in '<>'])
        o['hash_disagree']=[x for x in hc if x!='WORLD' and hb[x][0]!=hc[x][0]]
        o['world']=ha['WORLD']==hb['WORLD']
        ms=[]
        for x in sorted(set(ska)|set(skb)):
            if x not in ska or x not in skb: ms.append({'m':x,'kind':'added' if x not in ska else 'deleted'}); continue
            a,b=ska[x][1:],skb[x][1:]
            lvl=next((j for j in range(4) if a[j]==b[j]),4)
            src=git('diff','--shortstat',c+'^',c,'--',os.path.relpath(skb[x][0],W)).strip()
            if not src and ha[x][0]==hb[x][0]: continue
            ms.append({'m':x,'kind':lvl if src else 'unedited','diff':src,'same':ha[x][0]==hb[x][0],'strict':ha[x][1]==hb[x][1],
              'parts':[p.split('=')[0] for p,q in zip(ha[x][2:],hb[x][2:]) if p!=q]})
        o['mods']=ms
    except Exception as e: o['fail']=repr(e)+l[-600:]
    json.dump(o,open(f'{S}/out/{i:02d}.json','w')); print(i,c,o.get('checked'),o.get('ndiff'),o.get('err_before'),o.get('err_after'),o.get('fail','')[:300],flush=True)
