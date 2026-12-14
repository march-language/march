#!/usr/bin/env bash
# Copies the user-facing skills in .claude/skills/ into a checkout of the
# public plugin repo march-language/march-skills, so that repo tracks this one.
#
# Usage: scripts/sync-march-skills.sh [--check] <march-skills checkout>
#
# For each skill in SKILLS, <dest>/skills/<name>/ becomes an exact copy of
# .claude/skills/<name>/ (files the source no longer has are deleted). The
# spec-search index is then rebuilt from this commit's specs/lang, specs/impl
# and specs/features straight into the destination (scripts/build-spec-index.sh
# with SPEC_SEARCH_DIR), so the published index is never older than the specs,
# whatever state this repo's own copy is in. The README's
# "Synced from march-language/march@<sha>" line is set to this commit.
#
# The rebuilt spec-search.db always differs byte-wise (it records the commit
# and date it was built from), and the README line moves with every commit.
# So when nothing else changed, both are put back and the checkout is left
# clean: a sync that would only restamp them publishes nothing.
#
# Prints "changed" or "unchanged" as its last line. --check additionally exits
# 1 when the checkout would change (and leaves the changes in place to inspect).
# Commits and pushes nothing; .github/workflows/sync-march-skills.yml does that.
#
# Must not include the compiler-only skills (march-debug, compiler-rc,
# compiler-builtin, steward): they depend on this repo's scripts.
set -euo pipefail

SKILLS=(march-lang march-test march-docs forge-search forge-add spec-search)

CHECK=0
if [[ "${1:-}" == "--check" ]]; then
  CHECK=1
  shift
fi
DEST="${1:?usage: sync-march-skills.sh [--check] <march-skills checkout>}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$REPO_ROOT/.claude/skills"

for cmd in git rsync; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "error: $cmd not found on PATH" >&2; exit 1; }
done
if [[ ! -f "$DEST/.claude-plugin/plugin.json" ]] || ! git -C "$DEST" rev-parse --git-dir >/dev/null 2>&1; then
  echo "error: $DEST is not a march-skills checkout (no .claude-plugin/plugin.json or not a git repo)" >&2
  exit 1
fi
if [[ -n "$(git -C "$DEST" status --porcelain)" ]]; then
  echo "error: $DEST has uncommitted changes; sync into a clean checkout" >&2
  exit 1
fi

for s in "${SKILLS[@]}"; do
  [[ -f "$SRC/$s/SKILL.md" ]] || { echo "error: $SRC/$s/SKILL.md not found" >&2; exit 1; }
  mkdir -p "$DEST/skills/$s"
  rsync -a --delete --exclude .DS_Store "$SRC/$s/" "$DEST/skills/$s/"
done

SPEC_SEARCH_DIR="$DEST/skills/spec-search" "$REPO_ROOT/scripts/build-spec-index.sh"

SHA="$(git -C "$REPO_ROOT" rev-parse HEAD)"
README="$DEST/README.md"
if ! grep -qE 'Synced from march-language/march@[0-9a-f]{7,40}' "$README"; then
  echo "error: $README has no 'Synced from march-language/march@<sha>' line" >&2
  exit 1
fi
sed -E "s#Synced from march-language/march@[0-9a-f]{7,40}#Synced from march-language/march@$SHA#" "$README" >"$README.tmp"
mv "$README.tmp" "$README"

STAMPED=(skills/spec-search/spec-search.db README.md)
REAL="$(git -C "$DEST" status --porcelain --untracked-files=all -- . \
  ':(exclude)skills/spec-search/spec-search.db' ':(exclude)README.md')"
if [[ -z "$REAL" ]]; then
  git -C "$DEST" checkout -- "${STAMPED[@]}"
  echo "unchanged"
  exit 0
fi

git -C "$DEST" status --short --untracked-files=all
echo "changed"
if [[ "$CHECK" == 1 ]]; then
  exit 1
fi
