#!/usr/bin/env python3
"""Give the stdlib's public signatures capture variables (ocap phase 8c-2).

In a public signature a bare function type captures nothing.  This runs the
compiler's capture pass over the whole stdlib in its migration mode
(MARCH_CAPTURES=all MARCH_CAPTURE_MIGRATE=1), which prints a fix for every
public function with a bare parameter that may hold a function value (a
capture variable on each such parameter, and on the clause where the body
runs it), and for every rule 3 or 4 finding that has one.  The fixes are
applied to the source tree and the pass is run again, until none is left.

    scripts/capture-migrate.py [--march PATH] [--stdlib DIR] [--rounds N] [--dry-run]

What the fixes cannot do (an arrow inside a type argument, a finding with no
fix) is left for a person; the last round's [capture-signature] lines list it.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def edits_of(fix):
    if fix["kind"] == "multi":
        return [e for x in fix["edits"] for e in edits_of(x)]
    return [fix]


def run(march, stdlib):
    with tempfile.TemporaryDirectory() as d:
        entry = os.path.join(d, "m.march")
        with open(entry, "w") as f:
            f.write("mod M do\n  fn main() do () end\nend\n")
        env = dict(os.environ, MARCH_STDLIB=stdlib, MARCH_CAPTURES="all", MARCH_CAPTURE_MIGRATE="1",
                   HOME=os.path.join(d, "home"))
        os.mkdir(env["HOME"])
        p = subprocess.run([march, "--check", entry], env=env, capture_output=True, text=True, cwd=d)
    fixes, findings = [], []
    for line in p.stderr.splitlines():
        if line.startswith("[capture-fix] "):
            fixes.append(json.loads(line[len("[capture-fix] "):]))
        elif line.startswith("[capture-signature] "):
            findings.append(line)
    return fixes, findings


def apply(fixes, dry_run):
    by_file = {}
    for d in fixes:
        for e in edits_of(d["fix"]):
            if e["kind"] != "replace" or e["start_line"] != e["end_line"]:
                print("skipped (not a one-line replace): %s:%d" % (d["file"], d["start_line"]), file=sys.stderr)
                continue
            key = (e["start_line"], e["start_col"], e["end_col"], e["text"])
            by_file.setdefault(os.path.realpath(d["file"]), set()).add(key)
    n = 0
    for path, edits in sorted(by_file.items()):
        with open(path) as f:
            lines = f.read().split("\n")
        # bottom-up, right to left: every edit's columns are the original's
        for (line, sc, ec, text) in sorted(edits, reverse=True):
            s = lines[line - 1]
            lines[line - 1] = s[:sc] + text + s[ec:]
            n += 1
        if dry_run:
            print("would edit %s (%d edits)" % (os.path.relpath(path, ROOT), len(edits)))
        else:
            with open(path, "w") as f:
                f.write("\n".join(lines))
    return n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--march", default=os.path.join(ROOT, "_build/default/bin/main.exe"))
    ap.add_argument("--stdlib", default=os.path.join(ROOT, "stdlib"))
    ap.add_argument("--rounds", type=int, default=6)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    for r in range(1, a.rounds + 1):
        fixes, findings = run(a.march, os.path.realpath(a.stdlib))
        n = apply(fixes, a.dry_run)
        print("round %d: %d fixes, %d edits; %d findings" % (r, len(fixes), n, len(findings)))
        if n == 0 or a.dry_run:
            for f in findings:
                print(f)
            return 0 if not findings else 1
    return 1


if __name__ == "__main__":
    sys.exit(main())
