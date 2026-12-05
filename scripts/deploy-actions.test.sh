#!/usr/bin/env bash
# Unit tests for the shared deploy pieces: the deploy-failure-issue and
# fly-builder-wait composite actions, and the wiring of reusable-fly-deploy.yml
# and reusable-deploy-failure-issue.yml around them.
#
# Every failure mode here is quiet. A reporter that dedupes on the wrong key
# files a new issue per failed release (or comments a failure into the wrong
# thread); one that closes on a dry run hides a real refusal; a builder wait
# that fails CLOSED blocks a release on an API blip, and one that never
# recognises the other repo's build lets two native-image compiles collide on
# the shared builder (allotmint #333, curtaincall #348). And a reusable that
# requests `issues: write` breaks every caller that does not grant it, even
# with the feature off. So these pin those edges, against stub `gh`.
#
# Usage: bash scripts/deploy-actions.test.sh
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
ACTIONS="$HERE/.github/actions"
WFS="$HERE/.github/workflows"
TMP="$(mktemp -d)"
cleanup_tmp() { [ -n "${TMP:-}" ] && [ -d "$TMP" ] && find "$TMP" -depth -delete; }
trap cleanup_tmp EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# --- stub gh -----------------------------------------------------------------
# Answers from fixture files in $FAKE, applying any --jq program with the real
# jq, so a wrong filter in the shipped script fails here the way it would live.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$CALLS"
jqprog=""; args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) jqprog="$2"; shift 2 ;;
    --paginate) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
emit() { # $1 = fixture file
  [ -f "$1" ] || { echo "stub: no fixture $1" >&2; exit 1; }
  if [ -n "$jqprog" ]; then jq -r "$jqprog" "$1"; else cat "$1"; fi
}
case "${args[0]} ${args[1]:-}" in
  "label create") [ "${LABEL_FAILS:-}" = 1 ] && exit 1; exit 0 ;;
  "issue create")
    [ "${CREATE_FAILS:-}" = 1 ] && { echo "HTTP 403" >&2; exit 1; }
    for ((i=0; i<${#args[@]}; i++)); do
      [ "${args[$i]}" = --body-file ] && cp "${args[$((i+1))]}" "$FAKE/created-body"
      [ "${args[$i]}" = --title ] && printf '%s' "${args[$((i+1))]}" > "$FAKE/created-title"
    done
    echo "https://github.com/o/r/issues/77"; exit 0 ;;
  "issue comment")
    for ((i=0; i<${#args[@]}; i++)); do
      [ "${args[$i]}" = --body-file ] && cp "${args[$((i+1))]}" "$FAKE/comment-body"
      [ "${args[$i]}" = --body ] && printf '%s' "${args[$((i+1))]}" > "$FAKE/comment-body"
    done
    exit 0 ;;
  "issue close") exit 0 ;;
  "run view") [ -f "$FAKE/failed.log" ] && cat "$FAKE/failed.log"; exit 0 ;;
  "api "*)
    path="${args[1]}"
    case "$path" in
      */issues\?*)          emit "$FAKE/issues.json" ;;
      */attempts/*/jobs*)   [ "${JOBS_FAIL:-}" = 1 ] && exit 1; emit "$FAKE/own-jobs.json" ;;
      */actions/workflows/*/runs*)
        [ "${RUNS_FAIL:-}" = 1 ] && { echo "HTTP 404" >&2; exit 1; }
        wf=${path#*/actions/workflows/}; wf=${wf%%/*}
        f="$FAKE/runs.$wf.json"; [ -f "$f" ] || f="$FAKE/runs.empty.json"; emit "$f" ;;
      */actions/runs/*/jobs*)
        id=${path#*/actions/runs/}; id=${id%%/*}; emit "$FAKE/jobs.$id.json" ;;
      */actions/runs/*)     emit "$FAKE/own-run.json" ;;
      *) echo "stub: unhandled api $path" >&2; exit 1 ;;
    esac ;;
  *) echo "stub: unhandled gh ${args[*]}" >&2; exit 1 ;;
esac
STUB
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

n=0
newcase() {
  n=$((n+1)); CASE="$TMP/case$n"; mkdir -p "$CASE/fake"
  export FAKE="$CASE/fake" CALLS="$CASE/calls" RUNNER_TEMP="$CASE"
  export GITHUB_OUTPUT="$CASE/out" GITHUB_STEP_SUMMARY="$CASE/summary"
  : > "$CALLS"; : > "$GITHUB_OUTPUT"; : > "$GITHUB_STEP_SUMMARY"
  echo '[]' > "$FAKE/issues.json"
  echo '{"jobs":[]}' > "$FAKE/own-jobs.json"
  echo '{"workflow_runs":[]}' > "$FAKE/runs.empty.json"
  unset LABEL_FAILS CREATE_FAILS JOBS_FAIL RUNS_FAIL
}
out() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | tail -n1; }

# =============================================================================
# deploy-failure-issue
# =============================================================================
DFI="$ACTIONS/deploy-failure-issue/deploy-failure-issue.sh"
[ -f "$DFI" ] && ok "deploy-failure-issue.sh exists" || bad "deploy-failure-issue.sh exists" "$DFI"

dfi() { # env overrides as args
  env GH_TOKEN=t REPO=o/r WORKFLOW=deploy-backend DEPLOY_REF=v1.2.3 RUN_ID=555 \
      RUN_ATTEMPT=2 RUN_URL=https://run/555 "$@" bash "$DFI" > "$CASE/stdout" 2> "$CASE/stderr"
}

# -- a first failure opens a labelled issue carrying the marker and the step --
newcase
cat > "$FAKE/own-jobs.json" <<'J'
{"jobs":[
 {"name":"deploy-runner / deploy","conclusion":"failure","steps":[
   {"name":"Fly build and deploy","conclusion":"success"},
   {"name":"Verify the app answers","conclusion":"failure"}]},
 {"name":"other","conclusion":"success","steps":[{"name":"x","conclusion":"failure"}]}]}
J
dfi CONCLUSION=failure DETAILS='**Rollback: ran and succeeded**'; rc=$?
[ $rc = 0 ] && ok "failure: exits 0" || bad "failure: exits 0" "rc=$rc $(cat "$CASE/stderr")"
grep -q '^gh label create deploy-failed' "$CALLS" && ok "failure: ensures the deploy-failed label" || bad "label" "$(cat "$CALLS")"
grep -q -- '--label deploy-failed' "$CALLS" && ok "failure: issue is labelled" || bad "issue label" "$(cat "$CALLS")"
[ "$(cat "$FAKE/created-title" 2>/dev/null)" = "Deploy failed: deploy-backend" ] && ok "failure: title names the workflow" || bad "title" "$(cat "$FAKE/created-title" 2>/dev/null)"
B="$FAKE/created-body"
grep -qF '<!-- deploy-failed:deploy-backend -->' "$B" 2>/dev/null && ok "failure: body carries the per-workflow marker" || bad "marker" "$(cat "$B" 2>/dev/null)"
grep -qF '`deploy-runner / deploy` → `Verify the app answers`' "$B" 2>/dev/null && ok "failure: names the failing step of a failed job" || bad "failing step" "$(cat "$B" 2>/dev/null)"
grep -qF '`other` → `x`' "$B" 2>/dev/null && bad "failure: ignores steps of a successful job" "$(cat "$B")" || ok "failure: ignores steps of a successful job"
grep -qF 'attempts/2/jobs' "$CALLS" && ok "failure: reads the reported attempt's jobs" || bad "attempt" "$(cat "$CALLS")"
grep -qF '**Rollback: ran and succeeded**' "$B" 2>/dev/null && ok "failure: caller details are included" || bad "details" "$(cat "$B" 2>/dev/null)"
grep -qF 'https://run/555' "$B" 2>/dev/null && ok "failure: links the run" || bad "run url" "$(cat "$B" 2>/dev/null)"
grep -qF 'v1.2.3' "$B" 2>/dev/null && ok "failure: names the ref" || bad "ref" "$(cat "$B" 2>/dev/null)"
[ "$(out issue)" = 77 ] && [ "$(out action)" = created ] && ok "failure: outputs issue=77 action=created" || bad "outputs" "$(cat "$GITHUB_OUTPUT")"

# -- an open issue with the SAME marker is commented on, not duplicated --------
newcase
cat > "$FAKE/issues.json" <<'J'
[{"number":5,"body":"<!-- deploy-failed:deploy-gateway -->\nother"},
 {"number":9,"pull_request":{},"body":"<!-- deploy-failed:deploy-backend -->"},
 {"number":12,"body":"<!-- deploy-failed:deploy-backend -->\nfirst"},
 {"number":3,"body":null}]
J
dfi CONCLUSION=failure; rc=$?
[ $rc = 0 ] && ok "repeat: exits 0" || bad "repeat: exits 0" "rc=$rc $(cat "$CASE/stderr")"
grep -q '^gh issue comment 12 ' "$CALLS" && ok "repeat: comments on the matching issue (#12, skipping a PR and another workflow's)" || bad "repeat comment" "$(cat "$CALLS")"
grep -q '^gh issue create' "$CALLS" && bad "repeat: opens no second issue" "$(cat "$CALLS")" || ok "repeat: opens no second issue"
[ "$(out issue)" = 12 ] && [ "$(out action)" = commented ] && ok "repeat: outputs issue=12 action=commented" || bad "outputs" "$(cat "$GITHUB_OUTPUT")"

# -- timed_out / startup_failure report like failure ---------------------------
for c in timed_out startup_failure; do
  newcase; dfi CONCLUSION=$c
  grep -q '^gh issue create' "$CALLS" && ok "$c: reported" || bad "$c: reported" "$(cat "$CALLS")"
done

# -- cancelled / skipped report nothing ----------------------------------------
for c in cancelled skipped neutral; do
  newcase; dfi CONCLUSION=$c; rc=$?
  [ $rc = 0 ] && ! grep -q '^gh issue \(create\|comment\)' "$CALLS" && ok "$c: nothing reported" || bad "$c: nothing reported" "rc=$rc $(cat "$CALLS")"
done

# -- success closes the open issue (default) ----------------------------------
newcase
echo '[{"number":12,"body":"<!-- deploy-failed:deploy-backend -->"}]' > "$FAKE/issues.json"
dfi CONCLUSION=success; rc=$?
grep -q '^gh issue comment 12 ' "$CALLS" && grep -q '^gh issue close 12' "$CALLS" && ok "success: comments + closes the open issue" || bad "success close" "rc=$rc $(cat "$CALLS")"
[ "$(out action)" = closed ] && ok "success: outputs action=closed" || bad "success output" "$(cat "$GITHUB_OUTPUT")"
grep -q '^gh label create' "$CALLS" && bad "success: creates no label" "$(cat "$CALLS")" || ok "success: creates no label"

newcase
echo '[{"number":12,"body":"<!-- deploy-failed:deploy-backend -->"}]' > "$FAKE/issues.json"
dfi CONCLUSION=success CLOSE_ON_SUCCESS=false
grep -q '^gh issue close' "$CALLS" && bad "success + close-on-success=false leaves it open" "$(cat "$CALLS")" || ok "success + close-on-success=false leaves it open"

newcase
dfi CONCLUSION=success; rc=$?
[ $rc = 0 ] && ! grep -q '^gh issue' "$CALLS" && ok "success with no open issue: no-op" || bad "success no-op" "rc=$rc $(cat "$CALLS")"

# -- the jobs API failing still opens the issue -------------------------------
newcase
dfi CONCLUSION=failure JOBS_FAIL=1; rc=$?
[ $rc = 0 ] && grep -qF 'did not name a failing step' "$FAKE/created-body" 2>/dev/null && ok "jobs API failure: issue still opened, says so" || bad "jobs api failure" "rc=$rc $(cat "$FAKE/created-body" 2>/dev/null)"

# -- a failed label create (no perms to create labels) is not fatal by itself --
newcase
dfi CONCLUSION=failure LABEL_FAILS=1; rc=$?
[ $rc = 0 ] && ok "label create failure tolerated" || bad "label create failure tolerated" "rc=$rc"

# -- a failed issue create FAILS the step and says which permission ----------
newcase
dfi CONCLUSION=failure CREATE_FAILS=1; rc=$?
[ $rc != 0 ] && grep -q 'issues: write' "$CASE/stdout" "$CASE/stderr" && ok "issue create failure: fails and names issues: write" || bad "create failure" "rc=$rc $(cat "$CASE/stdout" "$CASE/stderr")"

# -- failed-log tail, only when asked -----------------------------------------
newcase
printf 'deploy\tstep\tline one\ndeploy\tstep\tError: boom\n' > "$FAKE/failed.log"
dfi CONCLUSION=failure FAILED_LOG_LINES=1
grep -q '^gh run view 555 ' "$CALLS" && grep -qF 'Error: boom' "$FAKE/created-body" && ! grep -qF 'line one' "$FAKE/created-body" \
  && ok "failed-log-lines=1: quotes only the last line" || bad "failed log" "$(cat "$CALLS") // $(cat "$FAKE/created-body" 2>/dev/null)"
newcase
printf 'x\n' > "$FAKE/failed.log"
dfi CONCLUSION=failure
grep -q '^gh run view' "$CALLS" && bad "failed-log-lines default: log not read" "$(cat "$CALLS")" || ok "failed-log-lines default: log not read"

# -- required inputs ----------------------------------------------------------
newcase
dfi CONCLUSION=failure WORKFLOW=; rc=$?
[ $rc != 0 ] && ok "empty workflow: refuses" || bad "empty workflow: refuses" "rc=$rc"

# -- an unsafe workflow name cannot break out of the marker / jq ---------------
newcase
dfi CONCLUSION=failure 'WORKFLOW=a"b'; rc=$?
[ $rc != 0 ] && ok "workflow name with a quote: refused" || bad "quoted workflow name" "rc=$rc $(cat "$CALLS")"

# =============================================================================
# fly-builder-wait
# =============================================================================
FBW="$ACTIONS/fly-builder-wait/wait-for-fly-builder.sh"
[ -f "$FBW" ] && ok "wait-for-fly-builder.sh exists" || bad "wait-for-fly-builder.sh exists" "$FBW"

fbw() {
  env GH_TOKEN=t GITHUB_REPOSITORY=me/mine OWN_RUN_ID=1 OWN_RUN_STARTED_AT=2026-12-05T10:00:00Z \
      POLL_SECONDS=0 MAX_WAIT_SECONDS=0 "$@" bash "$FBW" > "$CASE/stdout" 2> "$CASE/stderr"
}
run_json() { # id started
  printf '{"workflow_runs":[{"id":%s,"status":"in_progress","run_started_at":"%s","html_url":"https://r/%s"}]}' "$1" "$2" "$1"
}

newcase; fbw GH_TOKEN=; rc=$?
[ $rc = 0 ] && grep -q '::warning::' "$CASE/stdout" && ok "wait: no token fails open with a warning" || bad "no token" "rc=$rc $(cat "$CASE/stdout")"

newcase; fbw SHARED_BUILDER_REPOS=; rc=$?
[ $rc = 0 ] && ! grep -q '^gh' "$CALLS" && ok "wait: no repos -> proceeds without an API call" || bad "no repos" "rc=$rc $(cat "$CALLS")"

newcase; fbw SHARED_BUILDER_REPOS=org/other RUNS_FAIL=1; rc=$?
[ $rc = 0 ] && grep -q 'failing open' "$CASE/stdout" && ok "wait: API error fails open" || bad "api error" "rc=$rc $(cat "$CASE/stdout")"

# other repo's legacy build step running -> blocks (cap 0 -> proceeds with the cap warning)
newcase
run_json 42 2026-12-05T11:00:00Z > "$FAKE/runs.release-please.yml.json"
echo '{"jobs":[{"name":"deploy","status":"in_progress","steps":[{"name":"Build + push native image on fly'"'"'s remote builder","status":"in_progress"}]}]}' > "$FAKE/jobs.42.json"
fbw SHARED_BUILDER_REPOS=org/other; rc=$?
[ $rc = 0 ] && grep -q 'cap' "$CASE/stdout" && grep -q 'org/other' "$CASE/stdout" && ok "wait: a running legacy build step blocks" || bad "legacy build blocks" "rc=$rc $(cat "$CASE/stdout")"

# the reusable's own step name counts as a build too
newcase
run_json 43 2026-12-05T11:00:00Z > "$FAKE/runs.release-please.yml.json"
echo '{"jobs":[{"name":"deploy-runner / deploy","status":"in_progress","steps":[{"name":"Fly build and deploy","status":"in_progress"}]}]}' > "$FAKE/jobs.43.json"
fbw SHARED_BUILDER_REPOS=org/other; rc=$?
grep -q 'cap' "$CASE/stdout" && ok "wait: the reusable's 'Fly build and deploy' step blocks" || bad "reusable build blocks" "rc=$rc $(cat "$CASE/stdout")"

# a reusable-called deploy job whose steps are not listed yet, started earlier -> pending, blocks
newcase
run_json 44 2026-12-05T09:00:00Z > "$FAKE/runs.release-please.yml.json"
echo '{"jobs":[{"name":"deploy-runner / deploy","status":"queued","steps":[]}]}' > "$FAKE/jobs.44.json"
fbw SHARED_BUILDER_REPOS=org/other
grep -q 'cap' "$CASE/stdout" && ok "wait: an earlier reusable deploy job not yet building blocks" || bad "earlier pending" "$(cat "$CASE/stdout")"

# the same, but it started LATER than us -> it waits for us, we proceed
newcase
run_json 45 2026-12-05T11:00:00Z > "$FAKE/runs.release-please.yml.json"
echo '{"jobs":[{"name":"deploy-runner / deploy","status":"queued","steps":[]}]}' > "$FAKE/jobs.45.json"
fbw SHARED_BUILDER_REPOS=org/other
grep -q 'cap' "$CASE/stdout" && bad "wait: a later pending deploy does not block" "$(cat "$CASE/stdout")" || ok "wait: a later pending deploy does not block"

# finished build -> idle
newcase
run_json 46 2026-12-05T09:00:00Z > "$FAKE/runs.release-please.yml.json"
echo '{"jobs":[{"name":"deploy-runner / deploy","status":"in_progress","steps":[{"name":"Fly build and deploy","status":"completed"}]}]}' > "$FAKE/jobs.46.json"
fbw SHARED_BUILDER_REPOS=org/other
grep -q 'free' "$CASE/stdout" && ok "wait: a finished build is idle" || bad "finished idle" "$(cat "$CASE/stdout")"

# a custom prefix list replaces the default
newcase
run_json 47 2026-12-05T11:00:00Z > "$FAKE/runs.release-please.yml.json"
echo '{"jobs":[{"name":"x","status":"in_progress","steps":[{"name":"Compile it","status":"in_progress"}]}]}' > "$FAKE/jobs.47.json"
fbw SHARED_BUILDER_REPOS=org/other 'BUILD_STEP_PREFIXES=Compile|Other'
grep -q 'cap' "$CASE/stdout" && ok "wait: BUILD_STEP_PREFIXES is honoured" || bad "custom prefixes" "$(cat "$CASE/stdout")"

# own run is never waited on
newcase
run_json 1 2026-12-05T09:00:00Z > "$FAKE/runs.release-please.yml.json"
fbw SHARED_BUILDER_REPOS=me/mine
grep -q 'free' "$CASE/stdout" && ok "wait: own run ignored" || bad "own run" "$(cat "$CASE/stdout")"

# =============================================================================
# workflow wiring
# =============================================================================
WIRE=$(ruby -ryaml -e '
  def say(ok, msg) puts((ok ? "ok " : "bad ") + msg) end
  fly = YAML.load_file(ARGV[0]); dfi = YAML.load_file(ARGV[1])
  fact = YAML.load_file(ARGV[2]); wact = YAML.load_file(ARGV[3])
  # psych (YAML 1.1) reads a bare `on:` key as boolean true
  on_ = ->(w) { w["on"] || w[true] }
  inp = on_.(fly)["workflow_call"]["inputs"]
  { "rollback-on-failure" => false, "failure-issue" => false, "shared-builder-repos" => "",
    "create-app" => false, "app" => "" }.each do |k, v|
    say(inp.key?(k) && inp[k]["default"] == v && inp[k]["required"] != true, "fly: input #{k} optional, default #{v.inspect}")
  end
  say(!fly.key?("permissions"), "fly: no top-level permissions (the issue job must be able to inherit the caller grant)")
  dep = fly["jobs"]["deploy"]
  say(dep["permissions"] == { "contents" => "read" }, "fly: deploy job is contents: read only")
  steps = dep["steps"]
  build = steps.find { |s| s["id"] == "deploy" }
  say(build && build["name"].start_with?("Fly build"), "fly: deploy step is named so fly-builder-wait recognises it")
  say(build && build["timeout-minutes"].to_s.include?("inputs."), "fly: deploy step has an input-driven timeout (a stall FAILS, not cancels)")
  pre = steps.find { |s| s["id"] == "pre" }
  say(pre && pre["if"].to_s.include?("inputs.rollback-on-failure"), "fly: pre-deploy capture only when rollback is on")
  rb = steps.find { |s| s["id"] == "rollback" }
  rif = rb && rb["if"].to_s
  say(rb && rif.include?("inputs.rollback-on-failure") && rif.include?("steps.health.outcome") &&
      rif.include?("steps.pre.outputs.image") && rif.include?("cancelled()"), "fly: rollback gated on input, health outcome, captured image, and covers cancel")
  say(rb && !rif.include?("steps.deploy.outcome == "), "fly: a failed build/deploy step never triggers rollback")
  w = steps.find { |s| s["id"] == "builder-wait" }
  say(w && w["uses"] == "chrischall/workflows/.github/actions/fly-builder-wait@main" && w["continue-on-error"] == true &&
      w["if"].to_s.include?("inputs.shared-builder-repos"), "fly: builder wait uses the action, opt-in, continue-on-error")
  say(w && steps.index(w) < steps.index(build), "fly: builder wait runs before the build")
  say(on_.(fly)["workflow_call"]["secrets"].key?("BUILDER_WAIT_TOKEN"), "fly: declares BUILDER_WAIT_TOKEN secret")
  hs = steps.find { |s| s["id"] == "health" }
  say(hs && hs["timeout-minutes"], "fly: health probe has a step timeout")
  fj = fly["jobs"]["failure-issue"]
  say(fj && !fj.key?("permissions"), "fly: failure-issue job inherits the caller grant (no permissions key)")
  say(fj && fj["needs"] == "deploy" && fj["if"].to_s.include?("inputs.failure-issue") && fj["if"].to_s.include?("failure()"), "fly: failure-issue job is opt-in and on failure")
  fs = fj && fj["steps"].find { |s| s["uses"].to_s.include?("deploy-failure-issue@main") }
  say(fs, "fly: failure-issue job uses the deploy-failure-issue action")
  outs = dep["outputs"] || {}
  say(outs.key?("rollback") && outs.key?("health"), "fly: deploy job exposes rollback/health outcomes")
  # reusable-deploy-failure-issue
  di = on_.(dfi)["workflow_call"]["inputs"]
  say(di["workflow"]["required"] == true, "dfi wf: workflow input required")
  %w[ref conclusion run-id run-attempt run-url sha details failed-log-lines close-on-success].each do |k|
    say(di.key?(k) && di[k]["required"] != true, "dfi wf: optional input #{k}")
  end
  say(di["conclusion"]["default"] == "failure", "dfi wf: conclusion defaults to failure")
  job = dfi["jobs"].values.first
  say(job["permissions"] == { "issues" => "write", "actions" => "read" }, "dfi wf: job grants issues: write + actions: read only")
  say(job["steps"].any? { |s| s["uses"] == "chrischall/workflows/.github/actions/deploy-failure-issue@main" }, "dfi wf: uses the action")
  # actions run their sibling scripts
  [[fact, "deploy-failure-issue.sh"], [wact, "wait-for-fly-builder.sh"]].each do |a, sh|
    st = a["runs"]["steps"].find { |s| s["run"] }
    say(st && st["run"].include?("$GITHUB_ACTION_PATH/#{sh}") && st["shell"] == "bash", "action runs #{sh}")
  end
' "$WFS/reusable-fly-deploy.yml" "$WFS/reusable-deploy-failure-issue.yml" \
  "$ACTIONS/deploy-failure-issue/action.yml" "$ACTIONS/fly-builder-wait/action.yml" 2>&1)
while IFS= read -r line; do
  case "$line" in
    "ok "*)  ok "${line#ok }" ;;
    "bad "*) bad "${line#bad }" "wiring" ;;
    *)       bad "wiring check crashed" "$line" ;;
  esac
done <<<"$WIRE"

grep -q 'scripts/deploy-actions.test.sh' "$WFS/ci.yml" && ok "ci.yml runs this file" || bad "ci.yml runs this file" "not wired"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
