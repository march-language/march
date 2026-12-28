#!/usr/bin/env bash
# bot-pr.sh: put regenerated, bot-owned files on a pull request.
#
#   scripts/bot-pr.sh BRANCH TITLE BODY PATH...
#
# main's branch rule rejects a direct push (GH013), a bot's included, so the docs
# bots propose their output instead. Each bot owns ONE branch: a newer run
# force-pushes it, so there is at most one open pull request per bot and it always
# holds the newest build.
#
# A pull request opened with GITHUB_TOKEN starts no `pull_request` workflow, so
# neither ci.yml nor doc-lint.yml reports on it, and it could never merge. This
# script therefore runs scripts/docs-only-checks.py itself: that passes main's
# required checks only when every changed file is one ci.yml ignores. A bot whose
# files ci.yml does read must not use this script as it is.
#
# It does not merge. A person does.
#
# Needs GH_TOKEN and GITHUB_REPOSITORY, the job permissions `contents`,
# `pull-requests` and `statuses: write`, and the repository setting Settings >
# Actions > General > "Allow GitHub Actions to create and approve pull requests".
# Test: scripts/test-bot-pr.sh.
set -euo pipefail

[ $# -ge 4 ] || { echo "usage: bot-pr.sh BRANCH TITLE BODY PATH..." >&2; exit 2; }
branch=$1 title=$2 body=$3
shift 3
here=$(cd "$(dirname "$0")" && pwd)
repo=$GITHUB_REPOSITORY
wait_s=${BOT_PR_WAIT:-3}

git config user.name  "github-actions[bot]"
git config user.email "github-actions[bot]@users.noreply.github.com"

git add -A -- "$@"
if git diff --cached --quiet; then
  echo "Nothing changed; no pull request needed."
  exit 0
fi
git commit -q -m "$title"
sha=$(git rev-parse HEAD)
git push --force origin "HEAD:refs/heads/$branch"

pr=$(gh api "repos/$repo/pulls?state=open&base=main&head=${repo%%/*}:$branch" --jq '.[0].number // empty')
if [ -n "$pr" ]; then
  echo "Updated pull request #$pr."
else
  if ! pr=$(gh api "repos/$repo/pulls" -f title="$title" -f body="$body" \
              -f head="$branch" -f base=main --jq .number); then
    echo "::error::Pushed $branch but could not open its pull request. If the message above says GitHub Actions is not permitted to create pull requests, turn on Settings > Actions > General > 'Allow GitHub Actions to create and approve pull requests' (the organization has the same setting)."
    exit 1
  fi
  echo "Opened pull request #$pr."
fi

# After a force-push the pull request can name the old commit for a moment, and
# docs-only-checks.py posts nothing for a commit that is not the head.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(gh api "repos/$repo/pulls/$pr" --jq .head.sha)" = "$sha" ] && break
  sleep "$wait_s"
done
PR=$pr SHA=$sha "$here/docs-only-checks.py"
