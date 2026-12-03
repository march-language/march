#!/usr/bin/env python3
"""why_diff.py BASE.ll NEW.ll : explain how two stdlib units differ.

Reports: functions added/removed/changed; changed functions that become equal
after renumbering string constants (@.strN/@.strcellN) and other numbered
globals; and non-function lines that differ, grouped by global-name family.
"""
import re, sys, collections
sys.path.insert(0, __import__("os").path.dirname(__file__))
from split_ll import parse_ll

def load(p):
    fns, other = {}, []
    for it in parse_ll(p):
        if it[0] == "fn":
            fns[it[1]] = "\n".join(it[3])
        else:
            other.append(it[1])
    return fns, other

NUM_GLOBALS = re.compile(r'@(\.str|\.strcell|\.ctordesc|\.recshape|\.authcell|\.calltags|\.fnt\.s|\.atomname_|\.hr_|\.test_name_)[0-9A-Za-z_.]*')
LOCAL = re.compile(r'%("(?:[^"\\]|\\.)*"|[-a-zA-Z$._0-9]+)')
def norm(t):
    t = NUM_GLOBALS.sub(lambda m: "@" + m.group(1) + "N", t)
    t = re.sub(r"(?m)^([-a-zA-Z$._0-9]+):", r"%\1:", t)   # block label definitions
    seen = {}
    def ren(m):
        k = m.group(1)
        if k not in seen:
            seen[k] = "%%v%d" % len(seen)
        return seen[k]
    t = LOCAL.sub(ren, t)
    t = re.sub(r"![0-9]+", "!N", t)
    return t

def family(line):
    m = re.match(r"^(@[^ =]+|declare|define|![^ ]*|attributes|target|source_filename|%[^ =]+)", line)
    if not m:
        return "(blank/other)"
    name = m.group(1)
    name = re.sub(r"[0-9]+", "N", name)
    name = re.sub(r"(@__march_cap[a-z]*_).*", r"\1*", name)
    name = re.sub(r"(@\.atomname_).*", r"\1*", name)
    if name.startswith("declare"):
        return "declare"
    return name[:40]

if __name__ == "__main__":
  b_f, b_o = load(sys.argv[1]); n_f, n_o = load(sys.argv[2])
  added = sorted(set(n_f) - set(b_f)); removed = sorted(set(b_f) - set(n_f))
  changed = [k for k in b_f if k in n_f and b_f[k] != n_f[k]]
  renum_only = [k for k in changed if norm(b_f[k]) == norm(n_f[k])]
  real = [k for k in changed if k not in renum_only]
  print("functions: added %d, removed %d, changed %d (renumbering only: %d, real: %d)" % (
      len(added), len(removed), len(changed), len(renum_only), len(real)))
  for k in added[:6]: print("  + " + k[:110])
  for k in removed[:6]: print("  - " + k[:110])
  for k in real[:8]: print("  ~ " + k[:110])
  bo = collections.Counter(b_o); no = collections.Counter(n_o)
  diff = collections.Counter()
  for l in (bo - no): diff["-" + family(l)] += (bo - no)[l]
  for l in (no - bo): diff["+" + family(l)] += (no - bo)[l]
  print("non-function lines differing, by family:", dict(diff.most_common(12)))
