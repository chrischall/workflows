#!/usr/bin/env bash
# Wait while ANOTHER REPO's build is on a Fly remote builder this repo shares,
# so two native-image compiles never land on it at once. Run by action.yml;
# scripts/deploy-actions.test.sh runs it against stub `gh`.
#
# Why: Fly org builders are shared across repos. Two overlapping ~8GB
# native-image compiles on one classic builder do not queue: the second push
# hangs and flyctl then fails with an h2c 500 (allotmint #333, curtaincall
# #348). Each repo serialises its OWN deploys with a concurrency group, but
# GitHub concurrency groups cannot span repositories. This is that cross-repo
# queue. Lifted from allotmint/curtaincall's scripts/ci/wait-for-fly-builder.sh.
#
# BUSY means one of the SHARED_BUILDER_REPOS has an active run of a shared
# workflow and either
#   - its build step (a step whose name starts with one of
#     BUILD_STEP_PREFIXES) is in_progress — this blocks whichever run started
#     first; or
#   - it started EARLIER than this run (run_started_at, strictly) and has not
#     yet completed its build step — the earlier run goes first. A run that
#     started later waits for us instead, so two runs cannot wait on each other.
# A job counts as a deploy when its steps include a build step or, before
# GitHub has listed its steps, when it is named `deploy`, `deploy-backend…`, or
# `<caller job> / deploy` (reusable-fly-deploy.yml's job, seen from a caller).
# A deploy-workflow run with no jobs listed yet counts as pending; a
# release-please run with none does not, until its deploy job exists.
#
# NEVER BLOCKS A RELEASE: waits at most MAX_WAIT_SECONDS (30 min), then
# proceeds with a ::warning::. Every lookup failure — no token, an API error,
# an unreadable answer — is a ::warning:: and an immediate exit 0. Callers
# also mark the step continue-on-error with its own timeout. Failing open
# costs, at worst, the collision this exists to avoid, which a re-run fixes;
# failing closed would cost a release.
#
# Env:
#   GH_TOKEN              a token that can read the OTHER repos' Actions runs.
#                         The job's GITHUB_TOKEN cannot see another private repo.
#   SHARED_BUILDER_REPOS  the other owner/repo(s) on this builder, space- or
#                         comma-separated. Empty: proceed at once.
#   OWN_RUN_ID            this run's id (github.run_id) — never waited on.
#   OWN_RUN_STARTED_AT    this run's run_started_at. Optional: read from
#                         GITHUB_REPOSITORY's run OWN_RUN_ID when unset. If it
#                         cannot be known, runs are not ordered and only a
#                         build that is actually running blocks.
#   SHARED_BUILDER_WORKFLOWS  default: deploy-backend.yml deploy-backend-dev.yml
#                         release-please.yml
#   BUILD_STEP_PREFIXES   `|`-separated step-name prefixes that mean "building".
#                         Default: "Build + push native image|Fly build" — the
#                         hand-rolled deploys' step and reusable-fly-deploy.yml's.
#   POLL_SECONDS / MAX_WAIT_SECONDS  default 30 / 1800.
set -uo pipefail

POLL_SECONDS=${POLL_SECONDS:-30}
MAX_WAIT_SECONDS=${MAX_WAIT_SECONDS:-1800}
BUILD_STEP_PREFIXES=${BUILD_STEP_PREFIXES:-Build + push native image|Fly build}
WORKFLOWS=${SHARED_BUILDER_WORKFLOWS:-deploy-backend.yml deploy-backend-dev.yml release-please.yml}
REPOS=${SHARED_BUILDER_REPOS:-}
REPOS=${REPOS//,/ }
OWN_RUN_ID=${OWN_RUN_ID:-}
OWN_STARTED=${OWN_RUN_STARTED_AT:-}

proceed() { echo "proceeding with the build: $*"; exit 0; }
fail_open() {
  echo "::warning::could not tell whether another repo's build is on the shared Fly builder, so not waiting — $*"
  proceed "builder state unknown (failing open)"
}

[ -n "${GH_TOKEN:-}" ] || fail_open "GH_TOKEN is not set (pass a token that can read the other repos' Actions runs)"
[ -n "${REPOS// /}" ] || proceed "SHARED_BUILDER_REPOS is empty — no other repo to wait for"

if [ -z "$OWN_STARTED" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "$OWN_RUN_ID" ]; then
  OWN_STARTED=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$OWN_RUN_ID" 2>/dev/null | jq -r '.run_started_at // empty' 2>/dev/null) || OWN_STARTED=""
fi
if [ -z "$OWN_STARTED" ]; then
  echo "::warning::this run's start time is unknown, so runs are not ordered — only another repo's build that is already running will be waited for"
fi

# One verdict per active run: `building`, `pending` (has not reached or not
# finished its build step) or `idle` (no backend deploy, or its build is done).
# shellcheck disable=SC2016 # a jq program, not a shell expansion
CLASSIFY='
  [ .jobs[]
    | . as $j
    | ([ (.steps // [])[] | select(.name as $n | any($p | split("|")[] | select(. != ""); . as $q | $n | startswith($q))) ] | first) as $s
    | if $s != null then
        (if $s.status == "in_progress" then "building"
         elif $s.status == "completed" then "idle"
         else "pending" end)
      elif $j.status != "completed" and ($j.name == "deploy" or ($j.name | startswith("deploy-backend")) or ($j.name | endswith(" / deploy"))) then "pending"
      else "idle" end
  ] as $v
  | if (.jobs | length) == 0 then
      # No jobs yet. A queued deploy run will build, so it is pending. A
      # queued release-please run usually cuts no release (its concurrency
      # group queues one per push during a long release), so it is idle
      # until its backend deploy job exists — which the job rules above then
      # catch. Treating it as pending cost up to the full cap for nothing.
      (if $wf == "release-please.yml" then "idle" else "pending" end)
    elif any($v[]; . == "building") then "building"
    elif any($v[]; . == "pending") then "pending"
    else "idle" end'

# Prints one "<repo> <url> <why>" line per run we must wait for. Returns 1 (with
# the reason on stdout) when anything could not be read.
blockers() {
  local repo wf json runs id started url jobs verdict
  for repo in $REPOS; do
    for wf in $WORKFLOWS; do
      if ! json=$(gh api "repos/$repo/actions/workflows/$wf/runs?per_page=30&exclude_pull_requests=true" 2>&1); then
        echo "listing $repo's $wf runs failed: $json"
        return 1
      fi
      if ! runs=$(jq -r '.workflow_runs[] | select(.status != "completed") | "\(.id) \(.run_started_at // "-") \(.html_url)"' <<<"$json" 2>&1); then
        echo "unreadable $repo $wf runs: $runs"
        return 1
      fi
      while read -r id started url; do
        [ -n "$id" ] || continue
        [ "$id" != "$OWN_RUN_ID" ] || continue
        if ! jobs=$(gh api "repos/$repo/actions/runs/$id/jobs?per_page=100" 2>&1); then
          echo "listing $repo run $id's jobs failed: $jobs"
          return 1
        fi
        if ! verdict=$(jq -r --arg p "$BUILD_STEP_PREFIXES" --arg wf "$wf" "$CLASSIFY" <<<"$jobs" 2>&1); then
          echo "unreadable $repo run $id jobs: $verdict"
          return 1
        fi
        case "$verdict" in
          building) echo "$repo $url (its build step is running on the builder)" ;;
          pending)
            # Earlier run_started_at goes first; RFC3339 UTC compares as text.
            if [ -n "$OWN_STARTED" ] && [ "$started" != "-" ] && [[ "$started" < "$OWN_STARTED" ]]; then
              echo "$repo $url (started $started, before this run — its build goes first)"
            fi
            ;;
        esac
      done <<<"$runs"
    done
  done
}

start=$SECONDS
while :; do
  if ! waiting=$(blockers); then
    fail_open "$waiting"
  fi
  [ -n "$waiting" ] || proceed "the shared Fly builder is free of other repos' builds"
  waited=$((SECONDS - start))
  if [ "$waited" -ge "$MAX_WAIT_SECONDS" ]; then
    echo "::warning::waited ${waited}s (cap ${MAX_WAIT_SECONDS}s) for the shared Fly builder and it is still wanted by: $(tr '\n' ';' <<<"$waiting") — building anyway rather than blocking the release. If the push hangs or flyctl fails with an h2c 500, re-run once that build has finished."
    proceed "wait cap reached"
  fi
  while read -r line; do
    echo "waiting for $line — ${waited}s so far, next check in ${POLL_SECONDS}s"
  done <<<"$waiting"
  sleep "$POLL_SECONDS"
done
