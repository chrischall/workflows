#!/usr/bin/env bash
# Unit tests for reusable-auto-merge.yml's
# `Say on the PR that a push after ready-to-merge is not armed` step (#409).
#
# Extracted from the shipped YAML at run time (as auto-merge-arm.test.sh does),
# run under `bash -e` like a GitHub `run:` block, with `gh` stubbed.
#
# What it pins: a push to a labelled PR posts ONE marker comment saying whether
# the new head will merge unreviewed (auto-merge on) or not at all (off), and
# how to go on; a second push updates it rather than adding another; the label
# applied again deletes it; nothing is said for a PR whose label is gone, that
# is closed, unreadable, or whose head has moved on; and the step never fails.
#
# Usage: bash scripts/push-after-arm.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
WF="$HERE/.github/workflows/reusable-auto-merge.yml"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

STEP="Say on the PR that a push after ready-to-merge is not armed"
# shellcheck disable=SC2016  # ruby source, not shell
ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  step = wf["jobs"].values.flat_map { |j| j["steps"] || [] }.find { |s| s["name"] == ARGV[1] }
  abort("could not find `#{ARGV[1]}`") unless step
  File.write(ARGV[2], step["run"])
  lits = (step["env"] || {}).reject { |_, v| v.to_s.include?("${{") }
  File.write(ARGV[3], lits.map { |k, v| "#{k}=#{v.to_s.inspect}" }.join("\n") + "\n")
' "$WF" "$STEP" "$TMP/step.sh" "$TMP/step.env" || { echo "FAIL: could not extract the step"; exit 1; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS"
case "$*" in
  "pr view"*)
    [ "$VIEW" = "__UNREADABLE__" ] && exit 1
    printf '%s' "$VIEW"; exit 0 ;;
  "api repos/"*"/events --paginate"*)
    # The latest time the arming label was applied, if any.
    [ -n "${RELABELLED:-}" ] && echo "$RELABELLED"; exit 0 ;;
  "api repos/"*"/comments --paginate"*)
    # The marker lookup: the stub answers with the existing id, if any.
    [ -n "${EXISTING:-}" ] && echo "$EXISTING"; exit 0 ;;
  "api -X POST"*|"api -X PATCH"*)
    # Keep the body the step sent, to assert on its wording.
    for a in "$@"; do case "$a" in body=*) printf '%s' "${a#body=}" > "$BODY";; esac; done
    exit "${WRITE_RC:-0}" ;;
  "api -X DELETE"*) exit "${WRITE_RC:-0}" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

HEAD=313143e2aaaabbbbccccddddeeeeffff00001111
ARMED_LABELS='[{"name":"enhancement"},{"name":"ready-to-merge"}]'
pr() { # pr <state> <auto on|off> [labels-json] [head]
  local auto=null labels="${3:-$ARMED_LABELS}"; [ "$2" = on ] && auto='{"mergeMethod":"SQUASH"}'
  printf '{"state":"%s","labels":%s,"autoMergeRequest":%s,"headRefOid":"%s"}' \
    "$1" "$labels" "$auto" "${4:-$HEAD}"
}

# run_case <name> <action> <view-json>; EXISTING / WRITE_RC from the caller.
run_case() {
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  CALLS="$dir/calls"; BODY="$dir/body"; : > "$CALLS"
  (
    set -a
    # shellcheck disable=SC1091  # the extracted step env
    . "$TMP/step.env"
    set +a
    GH_TOKEN=x REPO=chrischall/example PR=469 PR_URL=https://github.com/chrischall/example/pull/469 \
      ACTION="$2" HEAD_SHA="$HEAD" PUSHED_AT=2026-12-11T19:09:28Z \
      RELABELLED="${RELABELLED:-}" VIEW="$3" EXISTING="${EXISTING:-}" WRITE_RC="${WRITE_RC:-0}" \
      CALLS="$CALLS" BODY="$BODY" NOTICE_SETTLE_WAIT=0 \
      bash -e "$TMP/step.sh"
  ) >"$dir/log" 2>&1
  RC=$?; CASE="$1"; LOG="$dir/log"
}
calls() { tr '\n' '|' < "$CALLS"; }
succeeds() { if [ "$RC" -eq 0 ]; then ok "$CASE: exits 0"; else bad "$CASE: exits 0" "rc=$RC $(tr '\n' ' ' < "$LOG")"; fi; }
called() { # called <yes|no> <pattern> <what>
  local got=no; grep -q -- "$2" "$CALLS" && got=yes
  if [ "$got" = "$1" ]; then ok "$CASE: $3"; else bad "$CASE: $3" "calls: $(calls)"; fi
}
body_has() {
  if [ -f "$BODY" ] && grep -qF -- "$1" "$BODY"; then ok "$CASE: says \"$1\""
  else bad "$CASE: says \"$1\"" "body: $(cat "$BODY" 2>/dev/null)"; fi
}

echo "── a push, auto-merge off: the PR is stuck, so say how to go on ──"
EXISTING='' run_case "push, off" synchronize "$(pr OPEN off)"
succeeds; called yes "api -X POST" "posts one notice"; called no "api -X PATCH" "does not patch"
body_has "<!-- push-after-arm -->"; body_has "will not merge on its own"; body_has "Commit 313143e"
body_has "comment \`/auto-review\`"; body_has "add it again"
called no "pr merge" "never arms or merges"; called no "pr edit" "never touches the label"

echo "── a push, auto-merge still on: it merges unreviewed, so say that ──"
EXISTING='' run_case "push, on" synchronize "$(pr OPEN on)"
succeeds; called yes "api -X POST" "posts one notice"
body_has "will merge without a review of it"; body_has "remove \`ready-to-merge\`"
# Removing the label leaves auto-merge on (nothing handles `unlabeled`), so the
# advice must say to disable it, or the unreviewed commit still merges (#410).
body_has "gh pr merge 469 --disable-auto"; body_has "Removing the label alone does not stop it"

echo "── a second push updates the notice instead of adding another ──"
EXISTING=4242 run_case "second push" synchronize "$(pr OPEN off)"
succeeds; called yes "api -X PATCH repos/chrischall/example/issues/comments/4242" "patches the existing notice"
called no "api -X POST" "posts no second notice"

echo "── the label applied again removes the notice ──"
EXISTING=4242 run_case "relabelled" labeled "$(pr OPEN on)"
succeeds; called yes "api -X DELETE repos/chrischall/example/issues/comments/4242" "deletes the notice"
called no "pr view" "reads nothing more"
EXISTING='' run_case "relabelled, no notice" labeled "$(pr OPEN on)"
succeeds; called no "api -X DELETE" "deletes nothing when there is none"

echo "── the label applied again after the push: a deliberate re-arm ──"
EXISTING='' RELABELLED=2026-12-11T19:09:40Z run_case "relabelled in the settle wait" synchronize "$(pr OPEN on)"
succeeds; called no "api -X POST" "posts nothing"; called no "api -X PATCH" "patches nothing"
EXISTING=4242 RELABELLED=2026-12-11T19:09:40Z run_case "relabelled, old notice" synchronize "$(pr OPEN on)"
succeeds; called yes "api -X DELETE" "drops the notice"
EXISTING='' RELABELLED=2026-12-11T19:08:49Z run_case "label from before the push" synchronize "$(pr OPEN off)"
succeeds; called yes "api -X POST" "still posts"

echo "── nothing to say ──"
EXISTING='' run_case "label gone (re-review de-armed)" synchronize "$(pr OPEN off '[{"name":"enhancement"}]')"
succeeds; called no "api -X POST" "posts nothing"
EXISTING=4242 run_case "label gone, old notice" synchronize "$(pr OPEN off '[]')"
succeeds; called yes "api -X DELETE" "drops the stale notice"; called no "api -X POST" "posts nothing"
EXISTING='' run_case "merged meanwhile" synchronize "$(pr MERGED off)"
succeeds; called no "api -X POST" "posts nothing"
EXISTING='' run_case "head moved on" synchronize "$(pr OPEN off '' deadbeefdeadbeef)"
succeeds; called no "api -X POST" "leaves it to the later push's run"
EXISTING='' run_case "PR unreadable" synchronize "__UNREADABLE__"
succeeds; called no "api -X POST" "posts nothing"

echo "── a failed write is a warning, never a failed run ──"
EXISTING='' WRITE_RC=1 run_case "post refused" synchronize "$(pr OPEN off)"
succeeds
if grep -q '::warning::could not post' "$LOG"; then ok "$CASE: warns"; else bad "$CASE: warns" "$(tr '\n' ' ' < "$LOG")"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
