#!/bin/sh
set -eu

example=$(CDPATH='' cd "$(dirname "$0")" && pwd)
compiler=${MARCH_APPROVAL_COMPILER:-march}
mode=${1:-}
file=approval_policy.march
rule=ApprovalPolicy.approval_decision
mutation=

case "$mode" in
  '') ;;
  --self-approval)
    rule=ApprovalPolicy.approval_status_decision
    mutation='/^[[:space:]]*status == 1 /s/ && who != requester//'
    ;;
  --always-deny)
    rule=ApprovalPolicy.approval_status_decision
    mutation='/^[[:space:]]*status == 1 && is_approver /s/status == 1 .*/false/'
    ;;
  --issuance|--early-issue)
    file=issuance_policy.march
    rule=IssuancePolicy.issue_intents
    if [ "$mode" = --early-issue ]; then
      mutation='/^[[:space:]]*if status == 2 /s/status == 2 && //'
    fi
    ;;
  *)
    printf '%s\n' 'Usage: sh check-policy.sh [--self-approval|--always-deny|--issuance|--early-issue]' >&2
    exit 2
    ;;
esac

cd "$example"
policy="src/$file"
if [ -n "$mutation" ]; then
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/march-policy.XXXXXX")
  sed "$mutation" "$policy" > "$scratch/$file"
  if cmp -s "$policy" "$scratch/$file"; then
    rm -r "$scratch"
    printf 'The %s mutation did not match the implementation guard.\n' "$mode" >&2
    exit 2
  fi
  printf 'Kept the mutated policy in %s for the proof recheck.\n' "$scratch"
  cd "$scratch"
  policy="$file"
fi

printf 'Checking %s%s\n' "$rule" "${mutation:+ with mutation $mode}"
printf 'Recheck from the repository root: sh examples/verified_purchase_request/check-policy.sh%s\n' "${mode:+ $mode}"
"$compiler" --guarantees --proof-diagnostics "$policy"
