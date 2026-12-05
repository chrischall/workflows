#!/usr/bin/env bash
# Open, comment on, or close the `deploy-failed` issue for one deploy workflow.
# Run by action.yml; scripts/deploy-actions.test.sh runs it against stub `gh`.
#
# One open issue per WORKFLOW, found by an HTML marker in its body rather than
# by title, so a retitle cannot orphan it and two deploys (backend, gateway,
# store lanes) each keep their own thread. Repeats comment on the open issue;
# a success closes it (unless CLOSE_ON_SUCCESS=false).
#
# Reconciled from mcp-host's and mcp-host-app's in-repo deploy-failure-issue.yml
# (which had diverged) and the inline "Alert on failure" steps in allotmint's
# and curtaincall's deploy-backend.yml.
#
# Env:
#   GH_TOKEN, REPO           token with issues: write (+ actions: read for the
#                            failing-step lookup, which is guarded)
#   WORKFLOW                 deploy name; keys the marker and the title
#   CONCLUSION               success | failure | timed_out | startup_failure
#                            report; anything else (cancelled, skipped) is a no-op
#   DEPLOY_REF, DEPLOY_SHA   what was being deployed (sha optional)
#   RUN_ID, RUN_ATTEMPT, RUN_URL   the run being reported on
#   DETAILS                  caller markdown added under the failing steps
#   FOOTER                   caller markdown replacing the default closing note
#   FAILED_LOG_LINES         quote the last N lines of the failed steps' log (0)
#   CLOSE_ON_SUCCESS         true (default) | false
#   LABEL_DESCRIPTION        description used when the label is first created
set -euo pipefail

WORKFLOW=${WORKFLOW:-}
CONCLUSION=${CONCLUSION:-failure}
DEPLOY_REF=${DEPLOY_REF:-}
DEPLOY_SHA=${DEPLOY_SHA:-}
RUN_ID=${RUN_ID:-}
RUN_ATTEMPT=${RUN_ATTEMPT:-1}
RUN_URL=${RUN_URL:-}
DETAILS=${DETAILS:-}
FOOTER=${FOOTER:-}
FAILED_LOG_LINES=${FAILED_LOG_LINES:-0}
CLOSE_ON_SUCCESS=${CLOSE_ON_SUCCESS:-true}
LABEL_DESCRIPTION=${LABEL_DESCRIPTION:-A deploy workflow failed — the deployment may be serving a version behind}
: "${REPO:?REPO is required}"

if [ -z "$WORKFLOW" ]; then
  echo "::error::deploy-failure-issue: the workflow input is required (it keys the issue)"
  exit 1
fi
# The name is spliced into a jq program and an HTML comment; refuse anything
# that could break out of either rather than trying to escape it.
case "$WORKFLOW" in
  *[\"\\\`\$]*|*"-->"*)
    echo "::error::deploy-failure-issue: workflow name '$WORKFLOW' contains a quote, backslash, backtick, \$ or -->"
    exit 1 ;;
esac
case "$FAILED_LOG_LINES" in ''|*[!0-9]*) FAILED_LOG_LINES=0 ;; esac

MARKER="<!-- deploy-failed:${WORKFLOW} -->"
TMPD=${RUNNER_TEMP:-$(mktemp -d)}
BODY_FILE="$TMPD/deploy-failed-body.md"

emit() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "$1" >> "$GITHUB_OUTPUT"; return 0; }
summary() { [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$1" >> "$GITHUB_STEP_SUMMARY"; return 0; }

find_existing() {
  # `.pull_request == null`: the issues endpoint returns PRs too.
  gh api "repos/${REPO}/issues?state=open&labels=deploy-failed&per_page=100" --paginate \
    --jq "[.[] | select(.pull_request == null)
          | select(.body != null and (.body | contains(\"$MARKER\")))
          | .number][0] // empty" 2>/dev/null | grep . | head -n1 || true
}

case "$CONCLUSION" in
  success)
    EXISTING=$(find_existing)
    if [ -n "$EXISTING" ] && [ "$CLOSE_ON_SUCCESS" = true ]; then
      gh issue comment "$EXISTING" --repo "$REPO" \
        --body "\`${WORKFLOW}\` succeeded at \`${DEPLOY_REF}\` (${RUN_URL}); closing."
      gh issue close "$EXISTING" --repo "$REPO"
      echo "Closed deploy-failed issue #${EXISTING}."
      summary "Deploy succeeded; closed deploy-failed issue #${EXISTING}."
      emit "issue=$EXISTING"; emit "action=closed"
    else
      emit "action=none"
    fi
    exit 0 ;;
  failure|timed_out|startup_failure) ;;
  *)
    echo "Conclusion '${CONCLUSION}': nothing to report."
    emit "action=none"
    exit 0 ;;
esac

# Idempotent; the label also lives in the fleet's labels.json, but a repo the
# label rollout has not reached must still get its issue.
gh label create deploy-failed --repo "$REPO" --color e11d21 \
  --description "$LABEL_DESCRIPTION" 2>/dev/null || true

# Which step failed, for the attempt being reported (a re-run answers for its
# own attempt). Guarded: without actions: read the issue still opens.
STEPS=""
if [ -n "$RUN_ID" ]; then
  # shellcheck disable=SC2016 # $j is a jq variable
  STEPS=$(gh api "repos/${REPO}/actions/runs/${RUN_ID}/attempts/${RUN_ATTEMPT}/jobs?per_page=100" \
    --paginate \
    --jq '.jobs[] | select(.conclusion == "failure") | . as $j
          | ($j.steps // [])[] | select(.conclusion == "failure")
          | "- `\($j.name)` → `\(.name)`"' 2>/dev/null || true)
fi
[ -n "$STEPS" ] || STEPS="- (the jobs API did not name a failing step — read the run)"

LOG=""
if [ "$FAILED_LOG_LINES" -gt 0 ] && [ -n "$RUN_ID" ]; then
  gh run view "$RUN_ID" --repo "$REPO" --log-failed > "$TMPD/failed.log" 2>/dev/null || true
  # Each line is "job<TAB>step<TAB>text"; keep the text.
  LOG=$(tail -n "$FAILED_LOG_LINES" "$TMPD/failed.log" 2>/dev/null | cut -f3- || true)
fi

{
  echo "$MARKER"
  echo
  echo "\`${WORKFLOW}\` ended \`${CONCLUSION}\` deploying \`${DEPLOY_REF:-?}\`${DEPLOY_SHA:+ (\`${DEPLOY_SHA}\`)}."
  echo
  echo "**Failing step(s)**"
  echo "$STEPS"
  if [ -n "$DETAILS" ]; then
    echo
    echo "$DETAILS"
  fi
  if [ -n "$LOG" ]; then
    echo
    echo "**Last ${FAILED_LOG_LINES} line(s) of the failed log**"
    echo '```'
    echo "$LOG"
    echo '```'
  fi
  echo
  echo "**Run:** ${RUN_URL:-?}"
  echo
  if [ -n "$FOOTER" ]; then
    echo "$FOOTER"
  else
    echo "A failed deploy usually leaves the previous version serving, so nothing else goes"
    echo "red: this issue is the record. Fix the cause, then re-run the deploy at the same ref."
    if [ "$CLOSE_ON_SUCCESS" = true ]; then
      echo "It closes itself on the next successful \`${WORKFLOW}\` run that reports here."
    else
      echo "Close it by hand once the deployment is verified."
    fi
  fi
} > "$BODY_FILE"

EXISTING=$(find_existing)
if [ -n "$EXISTING" ]; then
  # Comment rather than rewrite: the first failure stays in the body and each
  # repeat is readable underneath it.
  if ! gh issue comment "$EXISTING" --repo "$REPO" --body-file "$BODY_FILE" >/dev/null; then
    echo "::error::could not comment on issue #${EXISTING} — the calling job needs 'permissions: issues: write'"
    exit 1
  fi
  echo "Commented on existing deploy-failed issue #${EXISTING}."
  summary "Deploy failure recorded on issue #${EXISTING}."
  emit "issue=$EXISTING"; emit "action=commented"
else
  if ! URL=$(gh issue create --repo "$REPO" --title "Deploy failed: ${WORKFLOW}" \
      --body-file "$BODY_FILE" --label deploy-failed); then
    echo "::error::could not open the deploy-failed issue — the calling job needs 'permissions: issues: write'"
    exit 1
  fi
  echo "Opened deploy-failed issue: ${URL}"
  summary "Deploy failure recorded on ${URL}"
  emit "issue=${URL##*/}"; emit "action=created"
fi
