#!/usr/bin/env bash
# Unit tests for the arm-gate action (which reusable-mcp-ci.yml's `Arm gate`
# step calls) and the report-ci-gated action (which reusable-mcp-ci.yml's and
# templates/ci-gradle.yml's `Report ci-gated status` steps call) — the two
# places that decide whether CI runs and whether the required `ci-gated`
# context gets posted.
#
# Both are pure bash over env vars with a single external dependency (`gh`), so
# they can be tested hermetically the same way `rollout.test.sh` tests the
# drift detector: stub `gh` on PATH and run the REAL script. The scripts are
# extracted from the shipped YAML at run time rather than copied here, so this
# exercises the file byte-for-byte with no test-only hooks in it — a change to
# the workflow that isn't reflected here fails rather than silently drifting.
#
# Why this file exists at all: the gate is the fleet's merge interlock. Getting
# it wrong in either direction is expensive and invisible — posting `success`
# too eagerly opens the merge button before CI ran; failing to post at all
# wedges every PR in the repo. Both have happened. The fork-PR row in
# particular encodes a bug that shipped: a fork's token is capped read-only, so
# the ci-gated POST 403'd, the gate job failed, every build step was skipped by
# `needs: gate`, and the PR went red without a single test having run.
#
# Every extracted step runs under the flags GitHub actually gives it: a
# workflow `run:` block gets `bash -e {0}`, and a composite action step with
# `shell: bash` gets `bash --noprofile --norc -e -o pipefail {0}`. Under a
# plain `bash` an unguarded non-zero merely continues, where production aborts
# the step — so a step that silently skips its remaining work on a transient
# error tests green (chrischall/workflows#213).
#
# Usage: bash scripts/gate.test.sh
set -uo pipefail   # deliberately no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
WF="$HERE/.github/workflows/reusable-mcp-ci.yml"
ACT="$HERE/.github/actions/arm-gate/action.yml"
FORK="$HERE/.github/actions/fork-ci-status/action.yml"
REP="$HERE/.github/actions/report-ci-gated/action.yml"
GRADLE="$HERE/templates/ci-gradle.yml"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# --- extract the scripts from the shipped workflow and actions -------------
# The arming decision exists ONCE, in the arm-gate composite action
# (fleet-audit#1142). reusable-mcp-ci.yml's `Arm gate` step used to carry an
# inline copy marked KEEP IN SYNC, and every gate fix (#283) had to land twice.
# Its gate job now calls the action; what is extracted from the workflow is
# that wiring (checked below). The reporter is the same story: it lived inline
# in reusable-mcp-ci.yml AND as a ~35-line copy in templates/ci-gradle.yml and
# 16 bespoke CI files, and the copies disagreed about a cancelled run. It is
# now the report-ci-gated action; both callers' wiring is checked below.
ruby -ryaml -rjson -e '
  wf = YAML.load_file(ARGV[0])
  gate = wf["jobs"]["gate"]["steps"].find { |s| s["name"] == "Arm gate" }
  rep  = wf["jobs"]["ci"]["steps"].find { |s| s["name"] == "Report ci-gated status" }
  abort("could not find `Arm gate` step") unless gate
  abort("could not find `Report ci-gated status` step") unless rep
  gr = YAML.load(File.read(ARGV[9]).gsub(/__[A-Z_]+__/, "x"))
  grep_ = gr["jobs"]["ci"]["steps"].find { |s| s["name"] == "Report ci-gated status" }
  abort("could not find `Report ci-gated status` step in ci-gradle.yml") unless grep_
  File.write(ARGV[1], JSON.generate({ "step" => gate, "outputs" => wf["jobs"]["gate"]["outputs"],
                                      "report" => rep, "gradle_report" => grep_,
                                      "gradle_last" => gr["jobs"]["ci"]["steps"].last["name"] }))
  ract = YAML.load_file(ARGV[8])
  rstep = ract["runs"]["steps"].find { |s| s["run"] }
  abort("could not find a run step in report-ci-gated") unless rstep
  File.write(ARGV[2], rstep["run"])
  File.write(ARGV[10], JSON.generate({ "inputs" => ract["inputs"], "env" => rstep["env"], "shell" => rstep["shell"] }))

  act = YAML.load_file(ARGV[3])
  step = act["runs"]["steps"].find { |s| s["run"] }
  abort("could not find a run step in arm-gate") unless step
  File.write(ARGV[4], step["run"])
  File.write(ARGV[7], JSON.generate({ "inputs" => act["inputs"], "outputs" => act["outputs"], "env" => step["env"], "id" => step["id"] }))

  # The fork reporter posts the SAME required context from a different repo
  # context, so it is the third place that can satisfy or block a merge.
  fork = YAML.load_file(ARGV[5])
  fstep = fork["runs"]["steps"].find { |s| s["run"] }
  abort("could not find a run step in fork-ci-status") unless fstep
  File.write(ARGV[6], fstep["run"])
' "$WF" "$TMP/gate.json" "$TMP/report.sh" "$ACT" "$TMP/armgate.sh" "$FORK" "$TMP/fork.sh" "$TMP/armgate.json" \
  "$REP" "$GRADLE" "$TMP/report.json" \
  || { echo "FAIL: could not extract steps from $WF / $ACT / $REP / $GRADLE"; exit 1; }

# --- fake gh ---------------------------------------------------------------
# Records the call instead of hitting the API, so a test can assert both THAT a
# status was posted and WHICH state it carried.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
# The gate reads the SHA's existing ci-gated status before posting `pending`,
# so it never reverts a terminal result a real CI run left there. Answer that
# read from the case's env; every other call just gets recorded.
case "$*" in
  # The fork reporter re-derives the gate's arming decision from the PR's
  # labels, because the run conclusion alone cannot tell "CI passed" from
  # "CI was deferred and skipped".
  #
  # MODELS REAL GITHUB, deliberately: `commits/{sha}/pulls` answers `[]` for a
  # fork PR, because the fork's head commit is not in the base repo. The stub
  # used to answer it with the labels, which is why 84 green tests sat on top
  # of a reporter that could never see an armed fork (skylight-mcp#148). Any
  # future lookup that reaches for this endpoint gets reality back.
  *"/commits/"*"/pulls"*)
    printf '[]\n' ;;
  # The working lookup: a fork PR IS listed among the base repo's open PRs.
  *"/pulls?state=open"*)
    [ "${PR_LOOKUP_FAILS:-}" = "1" ] && exit 1
    if [ "${PR_ABSENT:-}" = "1" ]; then exit 0; fi
    LABELS="${PR_LABELS-}" HEAD_SHA="${SHA}" jq -nc '
      { head: { sha: env.HEAD_SHA },
        labels: (env.LABELS | if . == "" then [] else split(",") end
                 | map({name: .})) }' ;;
  # fleet-audit#283: a fork is armed for ONE commit — the one auto-review
  # passed, recorded as an `auto-review/armed` status on that SHA. Answer the
  # lookup with that status's created_at, or nothing when the commit was never
  # reviewed.
  *"/commits/"*"/statuses"*"auto-review/armed"*)
    [ "${ARMED_READ_FAILS:-}" = "1" ] && exit 1
    printf '%s\n' "${ARMED_AT-}" ;;
  *"/commits/"*"/statuses"*)
    [ "${CI_GATED_READ_FAILS:-}" = "1" ] && exit 1
    printf '%s\n' "${EXISTING_CI_GATED-}" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

BASE=chrischall/example-mcp
# When auto-review recorded the reviewed commit (the `auto-review/armed`
# status), and CI-run creation times either side of it.
REVIEWED=2026-09-23T10:00:00Z
AFTER=2026-09-23T10:05:00Z
BEFORE=2026-09-23T09:59:59Z

# posted_state — the `state=` of the ci-gated POST, or "none".
posted_state() {
  # Read the state off the POST line only. Scanning the whole call log made
  # this read `state=` out of any other recorded URL — the open-PR lookup
  # (`pulls?state=open`) landed first and every fork case reported "open".
  local line
  line="$(grep 'statuses/' "$1" | head -1)"
  [ -n "$line" ] || { echo none; return; }
  printf '%s' "$line" | grep -oE 'state=[a-z]+' | head -1 | cut -d= -f2
}

# gate_case <name> <want_run> <want_post> [ENV=val ...]
gate_case() {
  local name="$1" want_run="$2" want_post="$3"; shift 3
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  export GITHUB_OUTPUT="$dir/out" GH_CALLS="$dir/gh"; : > "$GITHUB_OUTPUT"; : > "$GH_CALLS"
  # Baseline: same-repo, un-armed, human PR, status mode, no ci-gated on the
  # SHA yet. These two are per-case knobs, so clear them or they leak forward.
  unset EXISTING_CI_GATED CI_GATED_READ_FAILS ARMED_AT ARMED_READ_FAILS
  export GH_TOKEN=x MODE=status EVENT_NAME=pull_request EVENT_ACTION=synchronize \
         EVENT_LABEL="" USER_TYPE=User HEAD_REF=feature HEAD_SHA=deadbeef \
         PR_HEAD_REPO="$BASE" LABELS="" REPO="$BASE" DEFER_FAILURE="$GATE_DEFER"
  local kv; for kv in "$@"; do export "${kv?}"; done

  bash $GATE_SHELL_FLAGS "$GATE_SCRIPT" >"$dir/log" 2>&1
  local got_run; got_run="$(grep -oE 'run=(true|false)' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2)"
  [ -z "$got_run" ] && got_run='(none)'
  local got_post; got_post="$(posted_state "$GH_CALLS")"

  if [ "$got_run" = "$want_run" ] && [ "$got_post" = "$want_post" ]; then
    ok "gate: $name (run=$got_run, post=$got_post)"
  else
    bad "gate: $name" "got run=$got_run post=$got_post; wanted run=$want_run post=$want_post
     $(sed 's/^/     /' "$dir/log")"
  fi
}

# report_case <name> <want_post> [ENV=val ...]
report_case() {
  local name="$1" want_post="$2"; shift 2
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  export GH_CALLS="$dir/gh"; : > "$GH_CALLS"
  export GH_TOKEN=x EVENT_NAME=pull_request RUN=true JOB_STATUS=success GATE_OUTCOME=success \
         HEAD_SHA=deadbeef PR_HEAD_REPO="$BASE" REPO="$BASE"
  local kv; for kv in "$@"; do export "${kv?}"; done

  # A composite step's `shell: bash` runs as bash -eo pipefail.
  bash -eo pipefail "$TMP/report.sh" >"$dir/log" 2>&1
  local rc=$?
  local got_post; got_post="$(posted_state "$GH_CALLS")"
  if [ "$got_post" = "$want_post" ] && [ "$rc" -eq 0 ]; then
    ok "report: $name (post=$got_post)"
  else
    bad "report: $name" "got post=$got_post rc=$rc; wanted $want_post rc=0
     $(sed 's/^/     /' "$dir/log")"
  fi
  REPORT_LAST_DESC="$(grep 'statuses/' "$GH_CALLS" | head -1 | sed -n 's/.*description=//p')"
}

echo "── reusable-mcp-ci.yml's gate job calls the one arm-gate action ──"
# A run: block here is the old inline copy coming back (fleet-audit#1142).
wiring() { jq -r "$1" "$TMP/gate.json"; }
if [ "$(wiring '.step.uses // ""')" = "chrischall/workflows/.github/actions/arm-gate@main" ]; then
  ok "gate job: Arm gate uses chrischall/workflows/.github/actions/arm-gate@main"
else bad "gate job: Arm gate uses the arm-gate action" "uses: $(wiring '.step.uses // "(none)"')"; fi
if [ "$(wiring '.step | has("run")')" = "false" ]; then ok "gate job: no inline copy of the gate script"
else bad "gate job: no inline copy of the gate script" "the Arm gate step still has a run: block"; fi
if [ "$(wiring '.step.id // ""')" = "gate" ]; then ok "gate job: step id is gate"
else bad "gate job: step id is gate" "id: $(wiring '.step.id // "(none)"')"; fi
if [ "$(wiring '.step.with.mode // ""')" = '${{ inputs.gate-mode }}' ]; then ok "gate job: passes gate-mode through as mode"
else bad "gate job: passes gate-mode through as mode" "mode: $(wiring '.step.with.mode // "(none)"')"; fi
# fail mode: the reusable shape fails `ci / ci` from the ci job, not the gate
# job, so the action must hand back the message and exit 0 here.
if [ "$(wiring '.step.with["defer-failure"] // "" | tostring')" = "true" ]; then ok "gate job: defers the fail-mode failure to the ci job"
else bad "gate job: defers the fail-mode failure to the ci job" "defer-failure: $(wiring '.step.with["defer-failure"] // "(none)" | tostring')"; fi
for o in run msg; do
  if [ "$(wiring ".outputs.$o // \"\"")" = "\${{ steps.gate.outputs.$o }}" ]; then ok "gate job: output $o comes from the action"
  else bad "gate job: output $o comes from the action" "$o: $(wiring ".outputs.$o // \"(none)\"")"; fi
done
act() { jq -r "$1" "$TMP/armgate.json"; }
if [ "$(act '.inputs["defer-failure"].default // "" | tostring')" = "false" ]; then ok "arm-gate: defer-failure is optional and off by default"
else bad "arm-gate: defer-failure is optional and off by default" "$(act '.inputs["defer-failure"] // "(none)" | tostring')"; fi
if [ "$(act '.env.DEFER_FAILURE // ""')" = '${{ inputs.defer-failure }}' ]; then ok "arm-gate: the script reads defer-failure"
else bad "arm-gate: the script reads defer-failure" "env DEFER_FAILURE: $(act '.env.DEFER_FAILURE // "(none)"')"; fi
if [ "$(act '.outputs.msg.value // ""')" = "\${{ steps.$(act .id).outputs.msg }}" ]; then ok "arm-gate: publishes msg"
else bad "arm-gate: publishes msg" "$(act '.outputs.msg // "(none)" | tostring')"; fi

# The reusable workflow's rows run the action's script with defer-failure on,
# exactly as the gate job invokes it.
GATE_SCRIPT="$TMP/armgate.sh"; GATE_SHELL_FLAGS="-eo pipefail"; GATE_DEFER=true
echo "── Arm gate (reusable-mcp-ci.yml), status mode ──"
gate_case "same-repo un-armed → blocked by pending"  false pending
gate_case "same-repo armed → run, gate posts nothing" true none    LABELS=ready-to-merge
gate_case "armed + non-arming label → no duplicate"  false none    LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=documentation
gate_case "armed + ready-to-merge label → run"       true  none    LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=ready-to-merge
gate_case "bot PR → always run"                      true  none    USER_TYPE=Bot
gate_case "release-please un-armed → pending"        false pending HEAD_REF=release-please--branches--main
gate_case "push event → run"                         true  none    EVENT_NAME=push PR_HEAD_REPO=""

echo "── Arm gate, fork PRs (status mode) ──"
# A fork's token is read-only, so the pending POST is impossible either way —
# the gate posts NOTHING for a fork, armed or not.
#
# What changed: an un-armed fork no longer RUNS. It used to build
# automatically, on the reasoning that the unreported `ci-gated` context blocked
# the merge regardless. `ci-fork-status.yml` now reports that context, so that
# reasoning is gone — and building unreviewed fork code before a maintainer has
# looked is the thing worth not doing. A fork now waits for `ready-to-merge`
# exactly as a same-repo PR does.
gate_case "fork un-armed → NO run, post nothing"     false none    PR_HEAD_REPO=someone/example-mcp
gate_case "fork armed → run, post nothing"           true  none    PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge ARMED_AT=$REVIEWED
gate_case "fork un-armed, release-please ref → none" false none    PR_HEAD_REPO=someone/example-mcp HEAD_REF=release-please--x
# fleet-audit#283: on a fork the LABEL is not the arming — it stays on the PR
# when the fork pushes again, and the fork's read-only token cannot remove it.
# The arming is the `auto-review/armed` status auto-review posts on the exact
# commit it passed. A later push is a commit nobody reviewed: no build.
gate_case "fork labelled, head never reviewed → NO run" false none PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge
gate_case "fork labelled, ready-to-merge event, head never reviewed → NO run" false none PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=ready-to-merge
# Cannot tell whether this commit was reviewed: fail the gate rather than
# conclude `success` having built nothing — ci-fork-status would mirror that
# success into a green ci-gated.
gate_case "fork labelled, reviewed-commit read fails → gate errors" '(none)' none PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge ARMED_READ_FAILS=1
# A same-repo PR never consults it: its label IS tied to the diff (a push
# re-reviews or keeps the standing verdict, per rereview_on_push).
gate_case "same-repo armed ignores the reviewed-commit status" true none LABELS=ready-to-merge ARMED_READ_FAILS=1
# #113 suppressed the duplicate build a relabel triggers on an armed fork. Not
# any more: ci-fork-status cannot see which runs built, only when each was
# created, so every run created after the arming must build or its skipped
# `success` would be mirrored green — over a real failure, if CI had failed.
gate_case "fork armed + non-arming label → rebuilds" true none    PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=documentation ARMED_AT=$REVIEWED
gate_case "fork armed + ready-to-merge label → run" true none    PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=ready-to-merge ARMED_AT=$REVIEWED

echo "── Arm gate, fail mode (legacy — must be untouched by the fork path) ──"
# In fail mode the un-armed block IS a red `ci / ci`. Arming a fork here would
# turn that block green before review, so the fork short-circuit must not apply.
gate_case "same-repo un-armed → no run, no post"     false none    MODE=fail
gate_case "same-repo armed → run"                    true  none    MODE=fail LABELS=ready-to-merge
gate_case "fork un-armed → still blocked red"        false none    MODE=fail PR_HEAD_REPO=someone/example-mcp
gate_case "fork armed → run"                         true  none    MODE=fail PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge ARMED_AT=$REVIEWED
gate_case "fork labelled, head never reviewed → blocked" false none MODE=fail PR_HEAD_REPO=someone/example-mcp LABELS=ready-to-merge

echo "── Arm gate, stale/duplicate delivery must not clobber a terminal ci-gated ──"
# honeybook-mcp#160. `ci-gated` is a mutable commit status keyed only by its
# context, so the last writer wins. The event payload's label list is a
# SNAPSHOT taken when GitHub queued the delivery: CI ran armed and posted
# `ci-gated: success`, then a duplicate `synchronize` for the SAME sha arrived
# ten seconds later carrying a label set from before `ready-to-merge` was
# added, took the un-armed path, and reverted the green to `pending`. The PR
# wedged — armed for auto-merge, blocked on a required status with no further
# event coming to clear it. A terminal state means real CI ran for this exact
# commit, so only a real run (the reporter, same SHA) may change it.
gate_case "un-armed, ci-gated success → leave it"    false none    EXISTING_CI_GATED=success
gate_case "un-armed, ci-gated failure → leave it"    false none    EXISTING_CI_GATED=failure
gate_case "un-armed, ci-gated error → leave it"      false none    EXISTING_CI_GATED=error
# Not terminal: re-posting pending is idempotent and keeps the block honest.
gate_case "un-armed, ci-gated pending → re-post"     false pending EXISTING_CI_GATED=pending
gate_case "un-armed, no ci-gated yet → post pending" false pending EXISTING_CI_GATED=""
# Fail-safe: if we cannot tell what is there, block.
gate_case "un-armed, status read fails → post"       false pending CI_GATED_READ_FAILS=1
# The guard is scoped to the un-armed POST only — an armed PR still runs real
# CI and its reporter still overwrites the SHA's status, green or red.
gate_case "armed, ci-gated success → still run CI"   true  none    LABELS=ready-to-merge EXISTING_CI_GATED=success
gate_case "armed, ci-gated failure → still run CI"   true  none    LABELS=ready-to-merge EXISTING_CI_GATED=failure
# fail mode posts nothing at all, so it cannot clobber and must not read.
gate_case "fail mode, ci-gated success → no post"    false none    MODE=fail EXISTING_CI_GATED=success

echo "── arm-gate composite as bespoke-CI repos call it (defer-failure off) ──"
# The same script as above, invoked the other way. Row-for-row the same matrix,
# because defer-failure must change nothing but fail mode's un-armed exit.
GATE_SCRIPT="$TMP/armgate.sh"; GATE_SHELL_FLAGS="-eo pipefail"; GATE_DEFER=false
gate_case "same-repo un-armed → blocked by pending"  false pending
gate_case "same-repo armed → run"                    true  none    LABELS=ready-to-merge
gate_case "armed + non-arming label → no duplicate"  false none    LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=documentation
gate_case "armed + ready-to-merge label → run"       true  none    LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=ready-to-merge
gate_case "bot PR → always run"                      true  none    USER_TYPE=Bot
gate_case "release-please un-armed → pending"        false pending HEAD_REF=release-please--branches--main
gate_case "push event → run"                         true  none    EVENT_NAME=push PR_HEAD_REPO=""
gate_case "fork un-armed → NO run, post nothing"     false none    PR_HEAD_REPO=someone/example
gate_case "fork armed → run, post nothing"           true  none    PR_HEAD_REPO=someone/example LABELS=ready-to-merge ARMED_AT=$REVIEWED
gate_case "fork un-armed, release-please ref → none" false none    PR_HEAD_REPO=someone/example HEAD_REF=release-please--x
gate_case "fork labelled, head never reviewed → NO run" false none PR_HEAD_REPO=someone/example LABELS=ready-to-merge
gate_case "fork labelled, ready-to-merge event, head never reviewed → NO run" false none PR_HEAD_REPO=someone/example LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=ready-to-merge
gate_case "fork labelled, reviewed-commit read fails → gate errors" '(none)' none PR_HEAD_REPO=someone/example LABELS=ready-to-merge ARMED_READ_FAILS=1
gate_case "same-repo armed ignores the reviewed-commit status" true none LABELS=ready-to-merge ARMED_READ_FAILS=1
gate_case "fork armed + non-arming label → rebuilds" true  none    PR_HEAD_REPO=someone/example LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=documentation ARMED_AT=$REVIEWED
gate_case "fork armed + ready-to-merge label → run"  true  none    PR_HEAD_REPO=someone/example LABELS=ready-to-merge EVENT_ACTION=labeled EVENT_LABEL=ready-to-merge ARMED_AT=$REVIEWED
gate_case "fail mode: same-repo un-armed → no run"   false none    MODE=fail
gate_case "fail mode: same-repo armed → run"         true  none    MODE=fail LABELS=ready-to-merge
gate_case "fail mode: fork un-armed stays blocked"   false none    MODE=fail PR_HEAD_REPO=someone/example
gate_case "fail mode: fork armed → run"              true  none    MODE=fail PR_HEAD_REPO=someone/example LABELS=ready-to-merge ARMED_AT=$REVIEWED
gate_case "fail mode: fork labelled, head never reviewed → blocked" false none MODE=fail PR_HEAD_REPO=someone/example LABELS=ready-to-merge
# Same clobber guard as the reusable workflow above — keep the rows in lockstep.
gate_case "un-armed, ci-gated success → leave it"    false none    EXISTING_CI_GATED=success
gate_case "un-armed, ci-gated failure → leave it"    false none    EXISTING_CI_GATED=failure
gate_case "un-armed, ci-gated error → leave it"      false none    EXISTING_CI_GATED=error
gate_case "un-armed, ci-gated pending → re-post"     false pending EXISTING_CI_GATED=pending
gate_case "un-armed, no ci-gated yet → post pending" false pending EXISTING_CI_GATED=""
gate_case "un-armed, status read fails → post"       false pending CI_GATED_READ_FAILS=1
gate_case "armed, ci-gated success → still run CI"   true  none    LABELS=ready-to-merge EXISTING_CI_GATED=success
gate_case "armed, ci-gated failure → still run CI"   true  none    LABELS=ready-to-merge EXISTING_CI_GATED=failure
gate_case "fail mode, ci-gated success → no post"    false none    MODE=fail EXISTING_CI_GATED=success

# fail mode's un-armed exit, both ways the action is invoked. Bespoke-CI repos
# use the action as the first step of the job whose check gates the merge, so
# it must fail that job itself. The reusable workflow's gate job instead hands
# the message to the ci job, which fails `ci / ci` — a red gate job there
# would skip ci and leave the required check never reported.
failmode_case() { # failmode_case <name> <defer> <want rc 0|1>
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  export GITHUB_OUTPUT="$dir/out" GH_CALLS="$dir/gh"; : > "$GITHUB_OUTPUT"; : > "$GH_CALLS"
  unset EXISTING_CI_GATED CI_GATED_READ_FAILS ARMED_AT ARMED_READ_FAILS
  export GH_TOKEN=x MODE=fail EVENT_NAME=pull_request EVENT_ACTION=synchronize \
         EVENT_LABEL="" USER_TYPE=User HEAD_REF=feature HEAD_SHA=deadbeef \
         PR_HEAD_REPO="$BASE" LABELS="" REPO="$BASE" DEFER_FAILURE="$2"
  bash -eo pipefail "$TMP/armgate.sh" >"$dir/log" 2>&1
  local rc=$? want="$3"
  if { [ "$want" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$want" != 0 ] && [ "$rc" -ne 0 ]; }; then ok "fail mode, $1: exit $want"
  else bad "fail mode, $1: exit $want" "rc=$rc log: $(tr '\n' ' ' < "$dir/log")"; fi
  if grep -q '^msg=CI is deferred until auto-review arms this PR' "$GITHUB_OUTPUT"; then ok "fail mode, $1: publishes msg"
  else bad "fail mode, $1: publishes msg" "$(cat "$GITHUB_OUTPUT")"; fi
  local errs=no; grep -q '::error::' "$dir/log" && errs=yes
  local want_err=yes; [ "$want" = 0 ] && want_err=no
  if [ "$errs" = "$want_err" ]; then ok "fail mode, $1: ::error:: in its own log=$want_err"
  else bad "fail mode, $1: ::error:: in its own log=$want_err" "log: $(tr '\n' ' ' < "$dir/log")"; fi
  if [ "$(posted_state "$GH_CALLS")" = none ]; then ok "fail mode, $1: posts nothing"
  else bad "fail mode, $1: posts nothing" "$(cat "$GH_CALLS")"; fi
}
failmode_case "bespoke job (defer-failure off) fails itself"       false 1
failmode_case "reusable gate job (defer-failure on) defers to ci" true  0
failmode_case "defer-failure unset behaves as off"                 ""    1

# The composite's contract with a consumer's reporter step: `is_fork` must be
# published on EVERY path, or a reporter guarding on it 403s on a fork.
armgate_is_fork() {
  local name="$1" want="$2"; shift 2
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  export GITHUB_OUTPUT="$dir/out" GH_CALLS="$dir/gh"; : > "$GITHUB_OUTPUT"; : > "$GH_CALLS"
  export GH_TOKEN=x MODE=status EVENT_NAME=pull_request EVENT_ACTION=synchronize \
         EVENT_LABEL="" USER_TYPE=User HEAD_REF=feature HEAD_SHA=deadbeef \
         PR_HEAD_REPO="$BASE" LABELS="" REPO="$BASE"
  local kv; for kv in "$@"; do export "${kv?}"; done
  bash -eo pipefail "$TMP/armgate.sh" >"$dir/log" 2>&1
  local got; got="$(grep -oE 'is_fork=(true|false)' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2)"
  [ -z "$got" ] && got='(unset)'
  if [ "$got" = "$want" ]; then ok "arm-gate is_fork: $name (=$got)"
  else bad "arm-gate is_fork: $name" "got $got, wanted $want"; fi
}
armgate_is_fork "same-repo un-armed"  false
armgate_is_fork "same-repo armed"     false LABELS=ready-to-merge
armgate_is_fork "bot PR"              false USER_TYPE=Bot
armgate_is_fork "push event"          false EVENT_NAME=push PR_HEAD_REPO=""
armgate_is_fork "fork"                true  PR_HEAD_REPO=someone/example
armgate_is_fork "fork in fail mode"   true  MODE=fail PR_HEAD_REPO=someone/example

echo "── Report ci-gated status (report-ci-gated action) ──"
report_case "same-repo tests passed → success"       success
report_case "same-repo tests failed → failure"       failure JOB_STATUS=failure
report_case "gate job errored → failure, not success" failure GATE_OUTCOME=failure RUN= JOB_STATUS=success
report_case "gate step errored (one-job CI) → failure" failure GATE_OUTCOME=failure RUN= JOB_STATUS=failure
report_case "fork passed → post nothing"             none    PR_HEAD_REPO=someone/example-mcp
report_case "fork failed → post nothing"             none    PR_HEAD_REPO=someone/example-mcp JOB_STATUS=failure
report_case "fork + gate errored → post nothing"     none    PR_HEAD_REPO=someone/example-mcp GATE_OUTCOME=failure RUN=
# The guard lives in the action, so a caller's `if: always()` is enough: an
# un-armed run (or a suppressed duplicate) must leave the gate's status alone —
# posting here would turn the gate's yellow `pending` into a green that no
# build earned.
report_case "un-armed (run=false) → post nothing"    none    RUN=false
report_case "un-armed, job green → post nothing"     none    RUN=false JOB_STATUS=success
report_case "push event → post nothing"              none    EVENT_NAME=push
# Cancelled: the one place the 16 copies disagreed (infra.md §1f). Decided
# once here: `error`, described as a cancellation. It blocks the merge exactly
# as `failure` does (the ruleset needs `success`), arm-gate and ci-fork-status
# treat it as terminal like `failure`, and stuck-arm-sweep skips it like
# `failure` — but a maintainer reading the PR sees "cancelled, re-run", not
# "CI failed" with a log that shows no failure.
report_case "cancelled run → error, not failure"     error   JOB_STATUS=cancelled
case "$REPORT_LAST_DESC" in
  *cancelled*) ok "report: a cancelled run says it was cancelled" ;;
  *) bad "report: a cancelled run says it was cancelled" "description: $REPORT_LAST_DESC" ;;
esac
report_case "gate errored, then cancelled → failure" failure GATE_OUTCOME=failure RUN= JOB_STATUS=cancelled

echo "── report-ci-gated: inputs, and both callers' wiring ──"
rj() { jq -r "$1" "$TMP/report.json"; }
for i in run gate-outcome job-status; do
  if [ "$(rj ".inputs[\"$i\"] // null | type")" = "object" ]; then ok "report-ci-gated: declares input $i"
  else bad "report-ci-gated: declares input $i" "missing"; fi
done
if [ "$(rj '.inputs["job-status"].required // false | tostring')" = "true" ]; then ok "report-ci-gated: job-status is required (job.status is the caller's)"
else bad "report-ci-gated: job-status is required" "$(rj '.inputs["job-status"] | tostring')"; fi
if [ "$(rj '.shell // ""')" = "bash" ]; then ok "report-ci-gated: shell bash"
else bad "report-ci-gated: shell bash" "shell: $(rj '.shell // "(none)"')"; fi
for pair in 'RUN=${{ inputs.run }}' 'GATE_OUTCOME=${{ inputs.gate-outcome }}' 'JOB_STATUS=${{ inputs.job-status }}' \
            'EVENT_NAME=${{ github.event_name }}' 'HEAD_SHA=${{ github.event.pull_request.head.sha }}' \
            'PR_HEAD_REPO=${{ github.event.pull_request.head.repo.full_name }}' 'REPO=${{ github.repository }}'; do
  k="${pair%%=*}"; v="${pair#*=}"
  if [ "$(rj ".env.$k // \"\"")" = "$v" ]; then ok "report-ci-gated: env $k"
  else bad "report-ci-gated: env $k" "got $(rj ".env.$k // \"(none)\"")"; fi
done

# caller_case <label> <jq path into gate.json> <run> <gate-outcome>
caller_case() {
  local label="$1" path="$2" want_run="$3" want_outcome="$4"
  local u; u="$(jq -r "$path.uses // \"\"" "$TMP/gate.json")"
  if [ "$u" = "chrischall/workflows/.github/actions/report-ci-gated@main" ]; then ok "$label: uses report-ci-gated@main"
  else bad "$label: uses report-ci-gated@main" "uses: ${u:-(none)}"; fi
  if [ "$(jq -r "$path | has(\"run\")" "$TMP/gate.json")" = "false" ]; then ok "$label: no inline reporter copy"
  else bad "$label: no inline reporter copy" "still has a run: block"; fi
  local w
  for w in "run=$want_run" "gate-outcome=$want_outcome" 'job-status=${{ job.status }}'; do
    local k="${w%%=*}" v="${w#*=}"
    if [ "$(jq -r "$path.with[\"$k\"] // \"\"" "$TMP/gate.json")" = "$v" ]; then ok "$label: with $k"
    else bad "$label: with $k" "got $(jq -r "$path.with[\"$k\"] // \"(none)\"" "$TMP/gate.json"), want $v"; fi
  done
  case "$(jq -r "$path.if // \"\"" "$TMP/gate.json")" in
    *'always()'*) ok "$label: runs always() (a failed or cancelled build still reports)" ;;
    *) bad "$label: runs always()" "if: $(jq -r "$path.if // \"(none)\"" "$TMP/gate.json")" ;;
  esac
}
caller_case "reusable-mcp-ci.yml" .report '${{ needs.gate.outputs.run }}' '${{ needs.gate.result }}'
caller_case "ci-gradle.yml"       .gradle_report '${{ steps.gate.outputs.run }}' '${{ steps.gate.outcome }}'
if [ "$(jq -r .gradle_last "$TMP/gate.json")" = "Report ci-gated status" ]; then ok "ci-gradle.yml: the reporter is the last step"
else bad "ci-gradle.yml: the reporter is the last step" "last: $(jq -r .gradle_last "$TMP/gate.json")"; fi
case "$(jq -r '.report.if // ""' "$TMP/gate.json")" in
  *"inputs.gate-mode == 'status'"*) ok "reusable-mcp-ci.yml: reporter only in status mode" ;;
  *) bad "reusable-mcp-ci.yml: reporter only in status mode" "if: $(jq -r '.report.if // ""' "$TMP/gate.json")" ;;
esac

echo "── fork-ci-status reporter (posts ci-gated from the BASE repo) ──"
# skylight-mcp#148. This reporter used to mirror the workflow_run CONCLUSION
# straight into `ci-gated`, which is not the same question. An un-armed fork PR
# DEFERS CI: the `ci` job is skipped (reusable shape) or its build steps are
# guarded off (bespoke single-job shape), and either way the run still concludes
# `success`. So the reporter posted `ci-gated: success` — a green required
# check — for a commit where nothing was built and no test ran. A maintainer
# then saw an all-green fork PR one click from merge; the PR that exposed this
# would have failed CI on a coverage threshold.
#
# The fix re-derives the gate's own arming rule from the PR's labels, read in
# the BASE repo where the token can actually see them. Un-decidable blocks.
fork_case() {
  local name="$1" want_post="$2"; shift 2
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  export GH_CALLS="$dir/gh"; : > "$GH_CALLS"
  unset EXISTING_CI_GATED CI_GATED_READ_FAILS PR_LOOKUP_FAILS PR_ABSENT ARMED_AT ARMED_READ_FAILS
  # Baseline: un-armed fork whose run went green because CI never ran. The run
  # was created five minutes after the reviewed-commit status an armed case
  # sets with ARMED_AT="$REVIEWED".
  export GH_TOKEN=x REPO="$BASE" SHA=deadbeef CONCLUSION=success RUN_URL="" PR_LABELS="" \
         RUN_CREATED_AT="$AFTER"
  local kv; for kv in "$@"; do export "${kv?}"; done

  bash -eo pipefail "$TMP/fork.sh" >"$dir/log" 2>&1
  local got_post; got_post="$(posted_state "$GH_CALLS")"
  if [ "$got_post" = "$want_post" ]; then
    ok "fork-status: $name (post=$got_post)"
  else
    bad "fork-status: $name" "got post=$got_post; wanted $want_post
     $(sed 's/^/     /' "$dir/log")"
  fi
}

# fork_desc_case <name> <want-substring> [ENV=val ...]
# Same fixture as fork_case, but asserts what the status SAYS. A leading "!"
# on the substring inverts the assertion. The state alone cannot catch #196:
# two different causes both post `pending`, and only the description tells a
# maintainer which one they are looking at.
fork_desc_case() {
  local name="$1" want="$2"; shift 2
  local negate=""; case "$want" in "!"*) negate=1; want="${want#!}" ;; esac
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  export GH_CALLS="$dir/gh"; : > "$GH_CALLS"
  unset EXISTING_CI_GATED CI_GATED_READ_FAILS PR_LOOKUP_FAILS PR_ABSENT ARMED_AT ARMED_READ_FAILS
  export GH_TOKEN=x REPO="$BASE" SHA=deadbeef CONCLUSION=success RUN_URL="" PR_LABELS="" \
         RUN_CREATED_AT="$AFTER"
  local kv; for kv in "$@"; do export "${kv?}"; done

  bash -eo pipefail "$TMP/fork.sh" >"$dir/log" 2>&1
  local hit=""; grep -qF -- "$want" "$GH_CALLS" && hit=1
  if { [ -n "$negate" ] && [ -z "$hit" ]; } || { [ -z "$negate" ] && [ -n "$hit" ]; }; then
    ok "fork-status desc: $name"
  else
    bad "fork-status desc: $name" "wanted ${negate:+NOT }to find [$want] in the posted status
     $(sed 's/^/     /' "$GH_CALLS")"
  fi
}

# The bug, stated as a test: a green run on an un-armed fork must not go green.
fork_case "un-armed, run success → pending not success" pending
fork_case "un-armed, run failure → pending"             pending CONCLUSION=failure
fork_case "un-armed, other labels only → pending"       pending PR_LABELS=documentation,bug

# Armed: CI really ran, so mirror it. This is the only path that may go green.
fork_case "armed, run success → success"                success PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED
fork_case "armed + other labels → success"              success PR_LABELS=bug,ready-to-merge,documentation ARMED_AT=$REVIEWED
fork_case "armed, run failure → failure"                failure PR_LABELS=ready-to-merge CONCLUSION=failure ARMED_AT=$REVIEWED
fork_case "armed, run cancelled → failure"              failure PR_LABELS=ready-to-merge CONCLUSION=cancelled ARMED_AT=$REVIEWED
fork_case "armed, run timed_out → failure"              failure PR_LABELS=ready-to-merge CONCLUSION=timed_out ARMED_AT=$REVIEWED
# A skipped/neutral RUN built nothing either — the second instance of the same
# bug, which mapped both to success.
fork_case "armed, run skipped → pending not success"    pending PR_LABELS=ready-to-merge CONCLUSION=skipped ARMED_AT=$REVIEWED
fork_case "armed, run neutral → pending not success"    pending PR_LABELS=ready-to-merge CONCLUSION=neutral ARMED_AT=$REVIEWED

# fleet-audit#283, the SHA half: the label outlives the commit it was granted
# for. A fork that pushes after its /auto-review keeps `ready-to-merge`, and a
# label check alone reported the new, unreviewed commit green.
fork_case "labelled, this commit never reviewed → pending" pending PR_LABELS=ready-to-merge
fork_case "labelled, reviewed-commit read fails → pending" pending PR_LABELS=ready-to-merge ARMED_READ_FAILS=1
# The timing half: armed-ness is decided when the run is REPORTED, but the gate
# decided whether to build when the run was CREATED. A run created before the
# arming deferred its build and concluded success; reported after the arming it
# went green (or overwrote a real failure). Only a run created at or after the
# arming built.
fork_case "run created before the arming → pending"      pending PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED RUN_CREATED_AT=$BEFORE
fork_case "run created before the arming keeps a failure" none  PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED RUN_CREATED_AT=$BEFORE EXISTING_CI_GATED=failure
fork_case "run created the second of the arming → mirrors" success PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED RUN_CREATED_AT=$REVIEWED
fork_case "run creation time unknown → pending"          pending PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED RUN_CREATED_AT=
# Still needs the label: a /auto-review that later came back `fail` de-armed.
fork_case "reviewed commit but label removed → pending"  pending PR_LABELS=bug ARMED_AT=$REVIEWED

# Fail-safe: an undecidable arming state must block, never satisfy. Same
# direction the gate takes when its own status read fails.
fork_case "PR lookup fails → pending"                   pending PR_LOOKUP_FAILS=1 PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED
fork_case "no PR for the sha → pending"                 pending PR_ABSENT=1 PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED
fork_case "PR found with no labels at all → pending"    pending PR_LABELS=""

# No-clobber, same rule as the gate (honeybook-mcp#160): a TERMINAL ci-gated
# means real CI ran for this exact commit, so a later un-armed or deferred
# delivery must not revert it to pending and wedge the PR.
fork_case "un-armed, ci-gated success → leave it"       none    EXISTING_CI_GATED=success
fork_case "un-armed, ci-gated failure → leave it"       none    EXISTING_CI_GATED=failure
fork_case "un-armed, ci-gated error → leave it"         none    EXISTING_CI_GATED=error
fork_case "un-armed, ci-gated pending → re-post"        pending EXISTING_CI_GATED=pending
# A real armed result still overwrites whatever is there, green or red.
fork_case "armed success over stale pending → success"  success PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED EXISTING_CI_GATED=pending
fork_case "armed failure over success → failure"        failure PR_LABELS=ready-to-merge ARMED_AT=$REVIEWED CONCLUSION=failure EXISTING_CI_GATED=success

# #196: THREE causes now post `pending`, so the description is the ONLY thing
# that tells them apart. Reported identically, a maintainer staring at an
# already-armed fork PR would go hunting for a `ready-to-merge` label that is
# sitting right there, when the real cause is a stub that predates the
# `pull-requests: read` grant — the exact rollout gap the fix's own sequencing
# note warned about. #199 added the third (resolved fine, matched no open PR),
# and collapsing it into "un-armed" is what made that bug take an hour to see.
#
# Each cause is pinned twice: once on the phrase it must carry, and once on the
# phrases belonging to the other two. A one-sided assertion silently stops
# discriminating the moment a description is reworded — which is exactly what
# happened to the un-armed row when #198 changed its wording from "a maintainer
# arms this fork PR" to "comment /auto-review to arm this fork PR", leaving
# `!arms this fork PR` matching nothing and passing vacuously.
fork_desc_case "lookup failed names the permission"      "pull-requests: read"  PR_LOOKUP_FAILS=1 PR_LABELS=ready-to-merge
fork_desc_case "lookup failed does not say un-armed"     "!arm this fork PR"    PR_LOOKUP_FAILS=1 PR_LABELS=ready-to-merge
fork_desc_case "lookup failed does not say no open PR"   "!no open PR"          PR_LOOKUP_FAILS=1 PR_LABELS=ready-to-merge

fork_desc_case "genuinely un-armed says ready-to-merge"  "ready-to-merge"       PR_LABELS=""
fork_desc_case "genuinely un-armed blames no permission" "!pull-requests: read" PR_LABELS=""
fork_desc_case "genuinely un-armed does not say no open PR" "!no open PR"       PR_LABELS=""

fork_desc_case "no open PR names that cause"             "no open PR"           PR_ABSENT=1 PR_LABELS=ready-to-merge
fork_desc_case "no open PR does not say un-armed"        "!arm this fork PR"    PR_ABSENT=1 PR_LABELS=ready-to-merge
fork_desc_case "no open PR blames no permission"         "!pull-requests: read" PR_ABSENT=1 PR_LABELS=ready-to-merge

# #283 adds a fourth: labelled, but not for this commit. A maintainer sees
# `ready-to-merge` on the PR and a pending check; the description has to say
# the label is for an older commit and how to re-arm, not "add the label".
fork_desc_case "unreviewed commit says so"               "not reviewed"         PR_LABELS=ready-to-merge
fork_desc_case "unreviewed commit says how to re-arm"    "/auto-review"         PR_LABELS=ready-to-merge
fork_desc_case "unreviewed commit blames no permission"  "!pull-requests: read" PR_LABELS=ready-to-merge
fork_desc_case "genuinely un-armed does not say not reviewed" "!not reviewed"   PR_LABELS=""

echo
# The harness must run each extracted step under the flags GitHub gives it —
# `bash -e` for a workflow `run:` block, `bash -eo pipefail` for a composite
# action's `shell: bash`. Under a plain `bash` an unguarded non-zero continues
# here and ABORTS in production, so every "the step still does its second job"
# assertion above silently tests nothing. That is exactly how #213 shipped a
# de-arm that skipped `--disable-auto` whenever the label call failed.
if grep -nE 'bash +"\$(TMP|WORK)/' "$0" >/dev/null; then
  bad "extracted steps run under an aborting shell" \
      "$(grep -nE 'bash +"\$(TMP|WORK)/' "$0" | head -3) — add -e (or -eo pipefail for a composite step)"
else ok "extracted steps run under an aborting shell, as GitHub does"; fi
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
