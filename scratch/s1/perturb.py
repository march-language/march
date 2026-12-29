import subprocess,os,sys,re
S='/tmp/claude-0/s/414901877777/scratchpad'; F=S+'/fp/lib/forgepm/web/client_ip.march'
orig=open(F).read()
def run(log,**e): subprocess.run([S+'/run.sh',log]+[f'{k}={v}' for k,v in e.items()],cwd=S+'/fp',check=True)
def H(f): return {l.split('\t')[0]:l.rstrip('\n').split('\t')[1:] for l in open(f)}
R=lambda a,b,c=1:(lambda s:(_ for _ in ()).throw(Exception('no match '+a)) if a not in s else s.replace(a,b,c) if c else s.replace(a,b))
def ren(s):
    h,t=s.split('fn resolve(conn) do'); return h+'fn resolve(conn) do'+re.sub(r'\bpeer\b','p0',t)
E=[
('B literal in body',R('"127.")','"127.0.")')),
('B rename a local',ren),
('B comment line above the fns',R('pfn is_loopback','-- a new line\npfn is_loopback')),
('B add an if in the body',R('None     -> peer\n','None     -> if peer == "" do "x" else peer end\n')),
('B add a private fn',R('pfn is_loopback','pfn extra(a) do a + 1 end\npfn is_loopback')),
('B rename a private fn',lambda s:s.replace('is_loopback','is_loop')),
('B annotate the param with its inferred type',R('fn resolve(conn) do','fn resolve(conn : Conn) do')),
('B annotate the result',R('fn resolve(conn) do','fn resolve(conn) : String do')),
('I result type changes (unannotated)',lambda s:s.replace('fn resolve(conn) do','fn resolve(conn) do\n  (resolve0(conn), 1)\nend\npfn resolve0(conn) do')),
('I add a parameter',R('fn resolve(conn) do','fn resolve(conn, extra) do\n  let _ = extra')),
('I rename the public fn',R('fn resolve(conn)','fn resolve2(conn)')),
('I add a public fn',R('pfn is_loopback','fn pub_extra(a) do a + 1 end\npfn is_loopback')),
('I add a public type',R('pfn is_loopback','type S1Zed = S1Foo(Int) | S1Bar\npfn is_loopback')),
('I add a needs line',R('needs IO.NetListen','needs IO.NetListen, IO.Console')),
('I body starts to use a capability',R('  let peer = HttpServer','  let _ = println("x")\n  let peer = HttpServer')),
]
sel=sys.argv[1:] 
base=H(S+'/h.a')
M='Forgepm.Web.ClientIp'
try:
  for i,(n,f) in enumerate(E):
    if sel and str(i) not in sel: continue
    s=f(orig); assert s!=orig
    open(F,'w').write(s)
    run(S+'/pl',S1_LOAD=S+'/st',S1_HASHES=S+'/h.b',S1_SUMMARY=S+'/sum.p1',**({'S1_UNSOUND':1} if os.environ.get('UNSOUND') else {}))
    run(S+'/pp',S1_SUMMARY=S+'/sum.p2')
    h=H(S+'/h.b'); log=open(S+'/pl').read()
    m=re.search(r'groups reused (\d+), checked (\d+)',log)
    a=base[M]; b=h.get(M)
    comp=[x.split('=')[0] for x,y in zip(a[2:],b[2:]) if x!=y] if b else '?'
    d=subprocess.run(['diff',S+'/sum.p1',S+'/sum.p2'],capture_output=True,text=True).stdout.splitlines()
    dl=[x for x in d if x[:1] in '<>']
    errs=sum(1 for l in open(S+'/sum.p2') if l.startswith('D error'))
    print(f"{n:45s} hash {'same' if b and a[0]==b[0] else 'CHANGED':8s} strict {'same' if b and a[1]==b[1] else 'CHANGED':8s} world {'same' if base['WORLD']==h['WORLD'] else 'CHANGED'} parts {comp} checked {m and m.group(2)} errors {errs} summary-diff {len(dl)}",flush=True)
    for x in dl[:4]: print('      ',x[:230])
finally: open(F,'w').write(orig)
