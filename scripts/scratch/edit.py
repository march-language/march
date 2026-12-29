import sys,shutil,os
S='/tmp/claude-0/s/754996973918/scratchpad/w/'
P=S+'forgepm/lib/forgepm/'
def rep(f,a,b,n=1):
    s=open(P+f).read(); assert s.count(a)>=1,(f,a); open(P+f,'w').write(s.replace(a,b,n))
def pristine():
    # only the files the edits touch, contents only
    for f in ['api/packages_handler.march','packages/name_policy.march','packages/packages.march','web/pages.march','mail/email.march','mail/email_json.march']:
        shutil.copyfile(S+'pristine-lib/forgepm/'+f,P+f)
E={
 'same':lambda:None,
 'handler':lambda:rep('api/packages_handler.march','Invalid version string','Invalid version text'),
 'leaf':lambda:rep('packages/name_policy.march','"org", "new"]','"org", "new", "zz1"]'),
 'wide':lambda:rep('packages/packages.march','if n < 1 || n > 3 do','if n < 1 || n > 4 do'),
 'view':lambda:rep('web/pages.march','Create account</button>','Create an account</button>'),
 'lines':lambda:rep('packages/packages.march','  pfn mk(major','  -- one more line\n  -- and another\n  pfn mk(major'),
 'newlet':lambda:rep('packages/packages.march','    let n = List.length(parts)\n','    let kept = List.filter(parts, fn p -> p != "x")\n    let n = List.length(kept)\n'),
 'type':lambda:(rep('mail/email.march','  subject:   String,\n','  subject:   String,\n  tag_zz:    String,\n'),
                rep('mail/email.march','    subject:   "",\n','    subject:   "",\n    tag_zz:    "",\n'),
                rep('mail/email_json.march','bcc: bcc, subject: subj,','bcc: bcc, subject: subj, tag_zz: "",')),
 'addfn':lambda:rep('packages/name_policy.march','fn is_reserved(name) do\n  List.member(reserved_names(), String.to_lowercase(name))','fn short_names(ns) do\n  List.filter(ns, fn n -> String.byte_size(n) < 40)\nend\n\nfn is_reserved(name) do\n  List.member(short_names(reserved_names()), String.to_lowercase(name))'),
}
pristine(); E[sys.argv[1]]()
