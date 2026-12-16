#!/usr/bin/env bash
# Settle a pull request's CI run at its first failed job.
#
# The job that calls `gh run cancel` is still running when the cancellation
# lands, so GitHub reports that job as "cancelled" too, not "failed". The first
# run with the cancel step (49705150115, PR #1538) ended with ten cancelled
# jobs and no red check: nothing said that `conformance` had failed. So the job
# first posts a commit status of its own, which a cancellation cannot rewrite.
#
# The status stays on the commit, so a re-run that passes has to clear it.
# Nothing here fails the job: a fork's token is read-only and only warns.
#
# Environment: GH_TOKEN, JOB_STATUS, JOB_NAME, SHA, and GitHub's own variables.
set -u

context="ci first failure: $(echo "$JOB_NAME" | xargs)"
run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"

post() { # <state> <description>
  gh api "repos/$GITHUB_REPOSITORY/statuses/$SHA" --silent \
    -f state="$1" -f context="$context" -f description="$2" -f target_url="$run_url" \
    || echo "::warning::could not post the commit status '$context'"
}

if [ "$JOB_STATUS" = success ]; then
  red=$(CONTEXT="$context" gh api "repos/$GITHUB_REPOSITORY/commits/$SHA/status?per_page=100" \
    --jq '.statuses[] | select(.context == env.CONTEXT and .state == "failure") | .context') || red=""
  [ -z "$red" ] || post success "passed on a re-run"
  exit 0
fi

echo "::error::$JOB_NAME failed; cancelling the rest of this run. This job will show as cancelled, not failed."
post failure "this job failed; the rest of the run was cancelled"
gh run cancel "$GITHUB_RUN_ID" --repo "$GITHUB_REPOSITORY" || echo "::warning::could not cancel the run"
exit 0
