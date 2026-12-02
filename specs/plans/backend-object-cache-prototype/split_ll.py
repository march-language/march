#!/usr/bin/env python3
"""Prototype for the backend object cache plan (P0/P2).

Usage:
  split_ll.py classify PROV.tsv USER_TYPES > classes.tsv
  split_ll.py split PROG.ll classes.tsv OUTDIR      # writes stdlib.ll, user.ll, stats
  split_ll.py fnbodies PROG.ll > bodies.tsv        # name<TAB>sha of body (for diffing)

Classifier (plan §3 P2): a function is "stdlib" only if its span is in stdlib/,
every host in its chain is stdlib, no mono() type list names a user type, it is
not an owned clone, and its derivations name no user function.  Everything
else, including names with no provenance row, is "user".
"""
import hashlib, re, sys, os

def load_prov(path):
    rows = {}
    for line in open(path):
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 5:
            continue
        name, span, host, derived, passes = parts[:5]
        rows[name] = (span, host, derived, passes)
    return rows

def classify(prov, user_types):
    utype_re = re.compile(r"\b(" + "|".join(map(re.escape, user_types)) + r")\b") if user_types else None
    memo = {}
    def is_std(name, depth=0):
        if name in memo:
            return memo[name]
        if depth > 50:
            return False
        r = prov.get(name)
        if r is None:
            memo[name] = False
            return False
        span, host, derived, passes = r
        if span != "-" and span != "<none>":
            ok = span.startswith("stdlib/") or "/stdlib/" in span
        else:
            # no own span: inherit, like Provenance.effective_span
            src = None
            if host != "-":
                src = host
            elif derived != "-":
                d0 = derived.split(";")[0]
                m = re.match(r"(?:mono|clone|hof_spec|defun|join_point|inlined_from|fusion)\(([^\[,)]+)", d0)
                if m: src = m.group(1)
            if src is None or src == name:
                memo[name] = False
                return False
            ok = is_std(src, depth + 1)
        if ok and host != "-":
            ok = is_std(host, depth + 1)
        if ok and derived != "-":
            for d in derived.split(";"):
                if d.startswith("clone(") and d.endswith(",owned)"):
                    ok = False; break
                if utype_re and d.startswith("mono(") and utype_re.search(d):
                    ok = False; break
                m = re.match(r"(hof_spec|fusion)\((.*)\)$", d)
                if m:
                    for f in m.group(2).split(","):
                        if f and f in prov and not is_std(f, depth + 1):
                            ok = False; break
                    if not ok:
                        break
        memo[name] = ok
        return ok
    return {n: ("stdlib" if is_std(n) else "user") for n in prov}

DEF_RE = re.compile(r'^define\s+(.*?)@("(?:[^"\\]|\\.)*"|[-a-zA-Z$._0-9]+)\(')

def parse_ll(path):
    """Split into ('other', lines) and ('fn', name, header_line, lines) items."""
    items = []
    lines = open(path).read().split("\n")
    i = 0
    while i < len(lines):
        ln = lines[i]
        m = DEF_RE.match(ln)
        if m:
            name = m.group(2).strip('"')
            body = [ln]
            i += 1
            while i < len(lines) and lines[i] != "}":
                body.append(lines[i]); i += 1
            body.append("}")
            i += 1
            items.append(("fn", name, m.group(1), body))
        else:
            items.append(("other", ln))
            i += 1
    return items

def to_declare(header):
    """define [linkage] [attrs] RET @name(PARAMS) ATTRS {  ->  declare RET @name(PARAMS)"""
    h = header.rstrip()
    if h.endswith("{"):
        h = h[:-1].rstrip()
    # cut after the matching close paren of the parameter list
    start = h.index("@")
    depth = 0; end = None
    for j in range(h.index("(", start), len(h)):
        c = h[j]
        if c == "(": depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                end = j; break
    pre = h[len("define"):start]
    for kw in ("internal", "private", "linkonce_odr", "weak_odr", "hidden", "dso_local",
               "fastcc", "noundef", "alwaysinline"):
        pre = re.sub(r"\b%s\b" % kw, "", pre)
    return "declare " + " ".join(pre.split()) + " " + h[start:end + 1]


GLOBAL_DEF = re.compile(r'^(@[-a-zA-Z$._0-9"]+) = ((?:dso_local |unnamed_addr |local_unnamed_addr )*)(global|constant) (.*)$')
LINKAGES = ("private", "internal", "linkonce", "linkonce_odr", "weak", "weak_odr", "common", "appending", "extern_weak", "external", "available_externally")

def read_type(rest):
    """Return the leading LLVM type of `rest`."""
    if rest[0] in "{[<":
        close = {"{": "}", "[": "]", "<": ">"}
        depth = 0
        for j, c in enumerate(rest):
            if c in "{[<": depth += 1
            elif c in "}]>":
                depth -= 1
                if depth == 0:
                    return rest[: j + 1]
    return rest.split(" ", 1)[0].rstrip(",")

def externalize_global(ln):
    """Turn an external-linkage global DEFINITION into a declaration (the
    shared/user unit keeps the definition)."""
    m = GLOBAL_DEF.match(ln)
    if not m:
        return ln
    name, quals, kind, rest = m.groups()
    ty = read_type(rest)
    return "%s = external %s %s" % (name, kind, ty)

LOCAL_LINK = re.compile(r"^define\s+(internal|private)\b")

def split(ll, classes_path, outdir):
    cls = {}
    for line in open(classes_path):
        n, c = line.rstrip("\n").split("\t")
        cls[n] = c
    items = parse_ll(ll)
    os.makedirs(outdir, exist_ok=True)
    stats = {"stdlib": [0, 0], "user": [0, 0], "local": [0, 0], "unknown_names": 0}
    for keep in ("stdlib", "user"):
        out = []
        fns = []
        for it in items:
            if it[0] == "other":
                ln = it[1]
                if keep == "stdlib":
                    ln = externalize_global(ln)
                out.append(ln); continue
            _, name, pre, body = it
            local = bool(LOCAL_LINK.match(body[0]))
            c = "local" if local else cls.get(name, "user")
            if keep == "stdlib":
                if c not in ("stdlib", "user", "local"):
                    pass
                stats[c][0] += 1; stats[c][1] += sum(len(x) + 1 for x in body)
                if name not in cls and not local:
                    stats["unknown_names"] += 1
            if local or c == keep:
                fns.append((name, "\n".join(body)))
            else:
                fns.append((name, to_declare(body[0])))
        # sorted function order: the plan emits the stdlib unit in symbol order
        body_txt = "\n\n".join(t for _, t in sorted(fns))
        open(os.path.join(outdir, keep + ".ll"), "w").write("\n".join(out) + "\n" + body_txt + "\n")
    with open(os.path.join(outdir, "stats"), "w") as f:
        for k in ("stdlib", "user", "local"):
            f.write("%s\t%d fns\t%d bytes\n" % (k, stats[k][0], stats[k][1]))
        f.write("non-local fns with no provenance row (counted as user)\t%d\n" % stats["unknown_names"])

def fnbodies(ll):
    for it in parse_ll(ll):
        if it[0] == "fn":
            txt = "\n".join(it[3])
            print("%s\t%s" % (it[1], hashlib.sha1(txt.encode()).hexdigest()))

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "classify":
        prov = load_prov(sys.argv[2])
        utypes = [t for t in open(sys.argv[3]).read().split() if t]
        for n, c in sorted(classify(prov, utypes).items()):
            print("%s\t%s" % (n, c))
    elif cmd == "split":
        split(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "fnbodies":
        fnbodies(sys.argv[2])
