#!/usr/bin/env python3
"""Give every function defined in the .ll a class, starting from the
provenance classes and adding name rules for what provenance does not cover.

usage: refine_classes.py classes.tsv llfns stdmods usertypes > classes2.tsv
Prints a reason column too: name<TAB>class<TAB>reason
"""
import re, sys
cls = dict(l.rstrip("\n").split("\t") for l in open(sys.argv[1]))
llfns = [l.strip() for l in open(sys.argv[2]) if l.strip()]
stdmods = set(l.strip() for l in open(sys.argv[3]) if l.strip())
utypes = [l.strip() for l in open(sys.argv[4]) if l.strip()]
utype_re = re.compile(r"(?<![A-Za-z0-9])(" + "|".join(map(re.escape, utypes)) + r")(?![A-Za-z0-9])") if utypes else None
SHARED = {"march_main", "march_text_end", "march_clo_drops_register", "main"}

def mod_of(name):
    m = re.match(r"^([A-Z][A-Za-z0-9_]*?)(?:__|\.)", name)
    return m.group(1) if m else None

def klass(name, depth=0):
    if depth > 10:
        return "user", "depth"
    if name in SHARED:
        return "shared", "shared"
    if name in cls and cls[name] == "stdlib":
        return "stdlib", "prov"
    for pre in ("$clodrop$", "$actordrop$"):
        if name.startswith(pre):
            c, _ = klass(name[len(pre):], depth + 1)
            return c, pre
    if name.endswith("$clo_wrap"):
        c, _ = klass(name[: -len("$clo_wrap")], depth + 1)
        return c, "clo_wrap"
    if name.startswith("__drop$") or name.startswith("__march_eq_"):
        if utype_re and utype_re.search(name):
            return "user", "glue-usertype"
        return "stdlib", "glue"
    if name.startswith("__mutco_"):
        mods = set(re.findall(r"([A-Z][A-Za-z0-9_]*)\.", name))
        return ("stdlib" if mods and mods <= stdmods else "user"), "mutco"
    if name.startswith("$Clo_"):
        # $Clo_<lam>$<n>_<hosttag>: hosttag is the host with '.' -> '_'
        m = re.search(r"\$\d+_([A-Z][A-Za-z0-9]*)_[A-Za-z0-9_]+$", name)
        if m and m.group(1) in stdmods and not (utype_re and utype_re.search(name)):
            return "stdlib", "clo-host"
        inner = re.sub(r"\$\d+$", "", name[len("$Clo_"):])
        if inner in cls:
            return klass(inner, depth + 1)
    if name in cls:
        # provenance says user; actor glue for a stdlib module has no span
        m = mod_of(name)
        if m and m in stdmods and name.split(m, 1)[1].startswith("__"):
            return "stdlib", "actor-glue"
        return "user", "prov"
    m = mod_of(name)
    if m and m in stdmods:
        return "stdlib", "module-prefix"
    return "user", "unknown"

for n in llfns:
    c, why = klass(n)
    print("%s\t%s\t%s" % (n, c, why))
