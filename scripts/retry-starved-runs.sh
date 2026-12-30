#!/bin/bash
# Restarts iOS test runs that GitHub cancelled because it had no free Mac. Never retries real
# failures, runs someone cancelled by hand, or runs replaced by a newer one on the same branch.
# Usage: GH_TOKEN=... scripts/retry-starved-runs.sh [--dry-run]
set -uo pipefail
REPO=${GITHUB_REPOSITORY:-ansh0968/claudebook}
MAX_ATTEMPTS=20
SINCE=$(date -u -d '2 days ago' +%Y-%m-%dT%H:%M:%SZ)
[ "${1:-}" = --dry-run ] && DRY=1 || DRY=

for WF in ios-smoke.yml build-ios.yml; do
  # The newest run per branch and event, if it finished without passing. Our own code only.
  RUNS=$(gh api "repos/$REPO/actions/workflows/$WF/runs?per_page=100" | jq -r --arg repo "$REPO" --arg since "$SINCE" '
    [.workflow_runs[] | select(.head_repository.full_name == $repo)]
    | group_by([.head_branch, .event]) | map(max_by(.run_number))[]
    | select(.created_at > $since and .status == "completed" and (.conclusion == "failure" or .conclusion == "cancelled"))
    | [.id, .run_attempt, .event, .head_branch] | @tsv') || { echo "could not list $WF runs"; continue; }

  while IFS=$'\t' read -r ID ATTEMPT EVENT BRANCH; do
    [ -n "$ID" ] || continue
    WHAT="$WF run $ID on $BRANCH (attempt $ATTEMPT)"
    if ! JOBS=$(gh api "repos/$REPO/actions/runs/$ID/jobs?per_page=100"); then echo "skip $WHAT: could not read its jobs"; continue; fi
    if [ "$(jq '[.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out")] | length' <<< "$JOBS")" != 0 ]; then
      echo "skip $WHAT: real failure"; continue
    fi
    STARVED=
    for JOB in $(jq -r '.jobs[] | select(.conclusion == "cancelled") | .id' <<< "$JOBS"); do
      NOTES=$(gh api "repos/$REPO/check-runs/$JOB/annotations" -q '.[].message')
      [[ "$NOTES" == *"not acquired by Runner of type hosted"* ]] && STARVED=1
    done
    [ -n "$STARVED" ] || { echo "skip $WHAT: not a missing Mac"; continue; }
    if [ "$EVENT" = pull_request ] &&
      [ "$(gh api "repos/$REPO/pulls?state=open&head=${REPO%/*}:$BRANCH" -q length)" = 0 ]; then
      echo "skip $WHAT: its pull request is closed"; continue
    fi
    if [ "$ATTEMPT" -ge "$MAX_ATTEMPTS" ]; then
      echo "::warning title=Gave up waiting for a Mac::$WHAT"; continue
    fi
    if [ -n "$DRY" ]; then echo "would retry $WHAT"; continue; fi
    gh api -X POST "repos/$REPO/actions/runs/$ID/rerun-failed-jobs" > /dev/null \
      && echo "::notice title=Back in the queue::$WHAT" || echo "could not retry $WHAT"
  done <<< "$RUNS"
done
