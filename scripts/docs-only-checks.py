#!/usr/bin/env python3
"""Pass main's required checks on a pull request that ci.yml does not run for.

main's branch rule requires ci.yml's checks. ci.yml skips a change that touches
only the paths in its `paths-ignore` (Markdown, the site's chrome), so on such a
pull request those checks never report and it can never merge. A branch rule
cannot look at paths, so the exception is made here: when EVERY file the pull
request changes is one ci.yml ignores, post each required check as a passed
commit status. Anything else posts nothing, and ci.yml's own run decides.

Runs from doc-lint.yml, after doc-lint passed, and from scripts/bot-pr.sh for the
docs bots' pull requests, which start no workflow. Both lists are read, not copied:
the paths from ci.yml, the check names from the branch rule.

  docs-only-checks.py              # needs GH_TOKEN, GITHUB_REPOSITORY, PR, SHA
  docs-only-checks.py --dry-run    # say what it would post
  docs-only-checks.py --self-test
"""
import json, os, re, subprocess, sys

CI = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".github", "workflows", "ci.yml")


def ignored_globs(text, trigger="pull_request"):
    """The `paths-ignore` list of one of ci.yml's triggers."""
    m = re.search(rf"^  {trigger}:\n((?:    .*\n|\s*\n)*)", text, re.M)
    block = re.search(r"^    paths-ignore:\n((?:      - .*\n)+)", m.group(1) if m else "", re.M)
    if not block:
        raise SystemExit(f"docs-only-checks: no {trigger} paths-ignore in ci.yml")
    return [l.strip()[2:].strip().strip("'\"") for l in block.group(1).splitlines()]


def matcher(glob):
    """GitHub's path-filter globs: `*` stops at a slash, `**` does not."""
    out, i = "", 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif glob.startswith("**", i):
            out, i = out + ".*", i + 2
        elif glob[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif glob[i] in "?+[]!":
            raise SystemExit(f"docs-only-checks: `{glob}` uses a pattern this script does not read")
        else:
            out, i = out + re.escape(glob[i]), i + 1
    return re.compile(out + r"\Z")


def first_checked_file(files, globs):
    """A changed path that ci.yml does run for, or None."""
    ms = [matcher(g) for g in globs]
    return next((f for f in files if not any(m.match(f) for m in ms)), None)


def gh(*args):
    # CLICOLOR_FORCE=1 (setup-ocaml exports it) makes gh colour JSON even into a pipe.
    r = subprocess.run(["gh", "api", *args], capture_output=True, text=True,
                       env={**os.environ, "CLICOLOR_FORCE": "0"})
    if r.returncode:
        raise SystemExit(f"docs-only-checks: gh api {args[0]} failed: {r.stderr.strip()}")
    return json.loads(r.stdout) if r.stdout.strip() else None


def main(dry_run):
    repo, pr, sha = (os.environ[k] for k in ("GITHUB_REPOSITORY", "PR", "SHA"))
    pull = gh(f"repos/{repo}/pulls/{pr}")
    if pull["head"]["sha"] != sha:
        print("a newer commit is on the pull request; its own run decides")
        return
    entries, page = [], 1
    while len(entries) < pull["changed_files"]:
        got = gh(f"repos/{repo}/pulls/{pr}/files?per_page=100&page={page}")
        if not got:
            break
        entries, page = entries + got, page + 1
    # The API lists at most 3000 files: a partial list proves nothing.
    if not entries or len(entries) != pull["changed_files"]:
        print(f"listed {len(entries)} of {pull['changed_files']} files; posting nothing")
        return
    # A rename counts under both names: code.ml -> code.md removes code.
    files = [p for e in entries for p in (e["filename"], e.get("previous_filename")) if p]
    with open(CI) as f:
        other = first_checked_file(files, ignored_globs(f.read()))
    if other:
        print(f"`{other}` is not a path ci.yml ignores: CI decides")
        return
    base = pull["base"]["ref"]
    names = sorted({c["context"] for r in gh(f"repos/{repo}/rules/branches/{base}")
                    if r["type"] == "required_status_checks"
                    for c in r["parameters"]["required_status_checks"]})
    print(f"{len(entries)} file(s), all ignored by ci.yml; passing {len(names)} required checks")
    for n in names:
        print(f"  {n}")
        if not dry_run:
            gh(f"repos/{repo}/statuses/{sha}", "-f", "state=success", "-f", f"context={n}",
               "-f", "description=not needed: ci.yml skips a change to these files only")


def self_test():
    with open(CI) as f:
        text = f.read()
    globs = ignored_globs(text)
    assert ignored_globs(text, "push") == globs, "ci.yml's two paths-ignore lists differ"
    skipped = ["README.md", "specs/a/b.md", "docs/x.md", "docs/_layouts/a/b.html", "docs/_config.yml",
               "docs/Gemfile.lock", "docs/CNAME", "docs/pagefind/x/y.js", "docs/a.png", "docs/a/b/c.webp",
               "docs/assets/march.js", "docs/assets/stdlib/list.js", "docs/assets/tetris/tetris.mjs",
               "docs/docs/stdlib/List.html"]
    for f in skipped:
        assert first_checked_file([f], globs) is None, f"ci.yml skips {f}"
    for f in ["lib/a.ml", "a.md.ml", "README.mdx", "stdlib/list.march", "docs/_includes/a.html",
              "docs/a.svg", "a.png", "docs/assets/march-repl.js", "docs/docs/x.html", "docs/assets/error-tour/a.march", "x/docs/_layouts/a.html", "docs/Gemfile/x.rb", ".github/workflows/ci.yml"]:
        assert first_checked_file(skipped + [f], globs) == f, f"ci.yml runs for {f}"
    print("docs-only-checks: self-test passed")


if __name__ == "__main__":
    self_test() if "--self-test" in sys.argv else main("--dry-run" in sys.argv)
