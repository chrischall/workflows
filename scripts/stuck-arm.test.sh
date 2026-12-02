#!/usr/bin/env bash
# Unit tests for `Sweep every fleet repo for armed PRs whose arming never ran`
# in stuck-arm-sweep.yml (issue #400).
#
# The sweep removes and re-adds `ready-to-merge`, which is the arming trigger,
# so both of its failure modes matter. Too timid, and PRs whose label event
# GitHub dropped sit un-armed forever, which is the bug it exists for. Too eager,
# and it arms a commit nobody vouched for: a push after the label, a label from
# a triage user, a PR someone deliberately turned auto-merge off on. Each row
# below pins one side of that line.
#
# Like followup.test.sh, the script is EXTRACTED from the shipped YAML and run
# under `bash -e`, as GitHub runs a `run:` block, with `gh` stubbed from
# per-path fixture files.
#
# Usage: bash scripts/stuck-arm.test.sh
set -uo pipefail   # deliberately no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
WF="$HERE/.github/workflows/stuck-arm-sweep.yml"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  step = wf["jobs"]["sweep"]["steps"].find { |s| s["name"] =~ /Sweep/ }
  abort("could not find the sweep step") unless step
  File.write(ARGV[1], step["run"])
  File.write(ARGV[1] + ".shell", step["shell"].to_s)
' "$WF" "$TMP/sweep.sh" || { echo "FAIL: could not extract the sweep step from $WF"; exit 1; }

REPO=chrischall/example-mcp
SHA=abcdef1234567890abcdef1234567890abcdef12

mkdir -p "$TMP/bin"
# gh: `gh api <path> [--paginate] [--jq F]` answers from $FIX/<path with / → _,
# query dropped>, applying --jq with the real jq. A missing fixture fails like an
# API error. Writes (`pr comment`, `pr edit`) are only logged; FAIL_ADD makes
# the re-add fail.
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_CALLS"
if [ "$1" = api ]; then
  shift; path=""; filter=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --jq) filter="$2"; shift 2 ;;
      -*) shift ;;
      *) [ -z "$path" ] && path="$1"; shift ;;
    esac
  done
  f="$FIX/$(printf '%s' "${path%%\?*}" | tr '/' '_')"
  [ -f "$f" ] || exit 1
  if [ -n "$filter" ]; then jq -r "$filter" "$f"; else cat "$f"; fi
  exit 0
fi
case "$*" in
  "pr edit"*"--add-label"*) [ -n "${FAIL_ADD:-}" ] && exit 1; exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/gh"
# Production runs GNU date (`date -d`); on macOS use coreutils' gdate.
if ! date -u -d '2026-01-01T00:00:00Z' +%s >/dev/null 2>&1; then
  if command -v gdate >/dev/null; then
    printf '#!/bin/sh\nexec gdate "$@"\n' > "$TMP/bin/date"; chmod +x "$TMP/bin/date"
  else
    echo "SKIP: needs GNU date (brew install coreutils)"; exit 0
  fi
fi

iso() { # iso <seconds ago>
  local t=$(( $(date +%s) - $1 ))
  date -u -r "$t" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$t" +%Y-%m-%dT%H:%M:%SZ
}

# stuck_case <name> <want: rearm|none|lost> [KEY=value ...]
# Defaults describe the textbook lost event: same-repo PR, labelled 2h ago by
# the release identity, head committed 3h ago, ci-gated pending, auto-merge off,
# nothing after the label. Each case overrides one thing.
stuck_case() {
  local name="$1" want="$2"; shift 2
  local dir; dir="$(mktemp -d "$TMP/case.XXXXXX")"
  local fix="$dir/fix"; mkdir -p "$fix"
  # knobs
  local head_repo="$REPO" draft=false auto_merge=null gated=pending labeler=chrischall
  local label_ago=7200 commit_ago=10800 after_event="" marker="" perm=read
  local fork_armed="" env=() kv
  for kv in "$@"; do
    case "$kv" in
      head_repo=*) head_repo="${kv#*=}" ;;   draft=*) draft="${kv#*=}" ;;
      auto_merge=*) auto_merge="${kv#*=}" ;; gated=*) gated="${kv#*=}" ;;
      labeler=*) labeler="${kv#*=}" ;;       label_ago=*) label_ago="${kv#*=}" ;;
      commit_ago=*) commit_ago="${kv#*=}" ;; after_event=*) after_event="${kv#*=}" ;;
      marker=*) marker="${kv#*=}" ;;         perm=*) perm="${kv#*=}" ;;
      fork_armed=*) fork_armed="${kv#*=}" ;;
      *) env+=("$kv") ;;
    esac
  done
  local label_at; label_at="$(iso "$label_ago")"
  local p="repos_${REPO//\//_}"
  echo '{"login":"chrischall"}' > "$fix/user"
  echo '[{"number":42,"pull_request":{}},{"number":7}]' > "$fix/${p}_issues"
  jq -n --arg hr "$head_repo" --argjson d "$draft" --argjson am "$auto_merge" --arg sha "$SHA" \
    '{state:"open",draft:$d,auto_merge:$am,head:{sha:$sha,repo:{full_name:$hr}}}' > "$fix/${p}_pulls_42"
  local statuses='[]'
  [ -n "$gated" ] && statuses=$(jq -nc --arg s "$gated" '[{context:"ci-gated",state:$s,updated_at:"x"}]')
  if [ -n "$fork_armed" ]; then
    statuses=$(jq -c --arg at "$(iso 7200)" '. + [{context:"auto-review/armed",state:"success",updated_at:$at}]' <<<"$statuses")
  fi
  jq -n --argjson s "$statuses" '{statuses:$s}' > "$fix/${p}_commits_${SHA}_status"
  jq -n --arg at "$(iso "$commit_ago")" '{commit:{committer:{date:$at}}}' > "$fix/${p}_commits_${SHA}"
  local after='[]'
  [ -n "$after_event" ] && after=$(jq -nc --arg e "$after_event" --arg at "$(iso 60)" '[{event:$e,created_at:$at}]')
  # Two pages, as --paginate prints them: the label on page 1, anything later on page 2.
  { jq -nc --arg at "$label_at" --arg who "$labeler" \
      '[{event:"labeled",label:{name:"auto-review"},created_at:"2020-01-01T00:00:00Z",actor:{login:"x"}},
        {event:"labeled",label:{name:"ready-to-merge"},created_at:$at,actor:{login:$who}}]'
    echo "$after"; } > "$fix/${p}_issues_42_events"
  if [ -n "$marker" ]; then
    jq -nc --arg b "<!-- stuck-arm-sweep:$marker -->" '[{id:1,body:$b}]' > "$fix/${p}_issues_42_comments"
  else
    echo '[]' > "$fix/${p}_issues_42_comments"
  fi
  jq -n --arg p "$perm" '{permission:$p}' > "$fix/${p}_collaborators_${labeler}_permission"
  cat > "$dir/fleet.json" <<JSON
{"defaults":{"pat_secret":"RELEASE_PAT"},"repos":[{"repo":"$REPO"}]}
JSON
  : > "$dir/gh"
  (
    cd "$dir" || exit 1
    export PATH="$TMP/bin:$PATH" GH_CALLS="$dir/gh" FIX="$fix"
    export GITHUB_REPOSITORY=chrischall/workflows GITHUB_STEP_SUMMARY="$dir/summary" \
           RELEASE_PAT=tok NULLNET_RELEASE_PAT=tok2 DRY_RUN=false MIN_AGE_SECONDS=1800
    for kv in "${env[@]+"${env[@]}"}"; do export "${kv?}"; done
    bash -e "$TMP/sweep.sh"
  ) >"$dir/log" 2>&1
  local rc=$?
  local removes adds comments got
  removes=$(grep -c -- 'pr edit 42 .*--remove-label ready-to-merge' "$dir/gh" || true)
  adds=$(grep -c -- 'pr edit 42 .*--add-label ready-to-merge' "$dir/gh" || true)
  comments=$(grep -c -- 'pr comment 42' "$dir/gh" || true)
  if [ "$removes$adds$comments" = 111 ] && [ "$rc" = 0 ]; then got=rearm
  elif [ "$removes$adds$comments" = 000 ] && [ "$rc" = 0 ]; then got=none
  elif [ "$removes$comments" = 11 ] && [ "$rc" != 0 ]; then got=lost
  else got="odd(remove=$removes add=$adds comment=$comments rc=$rc)"; fi
  if [ "$got" = "$want" ]; then
    ok "$name → $got"
  else
    bad "$name" "got $got, wanted $want
$(sed 's/^/     log> /' "$dir/log" | head -12)
$(sed 's/^/     gh> /' "$dir/gh" | head -14)"
  fi
  cp "$dir/summary" "$TMP/last-summary" 2>/dev/null || : > "$TMP/last-summary"
}

echo "── Stuck-arm sweep: re-arms a lost label event ──"
stuck_case "label 2h old, auto-merge off, CI never ran"            rearm
stuck_case "already green (ci-gated success) but never armed"      rearm gated=success
stuck_case "fail-mode repo with no ci-gated status"                rearm gated=
stuck_case "labelled by a writer, not the release identity"        rearm labeler=someone perm=write
stuck_case "marker for an OLDER head does not block this one"      rearm marker=0000000000000000000000000000000000000000
stuck_case "arm ran (auto_squash_enabled) but the CI run was lost"  rearm auto_merge='{"merge_method":"squash"}' after_event=auto_squash_enabled

echo "── …and leaves everything else alone ──"
stuck_case "auto-merge on and CI green: nothing was lost"          none auto_merge='{"merge_method":"squash"}' gated=success
stuck_case "auto-merge on, fail-mode repo (no ci-gated)"           none auto_merge='{"merge_method":"squash"}' gated=
stuck_case "label only 10 minutes old (run may be queued)"         none label_ago=600
stuck_case "CI ran and failed"                                     none gated=failure
stuck_case "CI errored"                                            none gated=error
stuck_case "head committed after the label"                        none commit_ago=60
stuck_case "auto-merge was turned off after the label"             none after_event=auto_merge_disabled
stuck_case "head force-pushed after the label"                     none after_event=head_ref_force_pushed
stuck_case "label from a triage user"                              none labeler=someone perm=read
stuck_case "label from a user whose permission is unreadable"      none labeler=someone perm=
stuck_case "already re-armed once for this head"                   none marker="$SHA"
stuck_case "draft PR"                                              none draft=true
stuck_case "fork PR is never touched"                              none head_repo=someone/example-mcp
stuck_case "dry run touches nothing"                               none DRY_RUN=true
stuck_case "repo whose PAT is absent is skipped"                   none RELEASE_PAT=
stuck_case "label removed but the re-add fails → run goes red"     lost FAIL_ADD=1

echo "── Reporting ──"
stuck_case "fork armed by /auto-review, CI never reported"         none head_repo=someone/example-mcp fork_armed=1
# shellcheck disable=SC2016  # literal backticks, not a command substitution
if grep -q 'comment `/auto-review`' "$TMP/last-summary"; then ok "fork case is reported in the summary"
else bad "fork case is reported in the summary" "$(cat "$TMP/last-summary")"; fi
# maxpreps-mcp#124: auto-merge switched on by hand on a fork whose CI was lost.
stuck_case "fork with auto-merge on by hand, CI never reported"    none head_repo=someone/example-mcp fork_armed=1 auto_merge='{"merge_method":"squash"}'
# shellcheck disable=SC2016  # literal backticks, not a command substitution
if grep -q 'comment `/auto-review`' "$TMP/last-summary"; then ok "a fork with auto-merge on is still reported"
else bad "a fork with auto-merge on is still reported" "$(cat "$TMP/last-summary")"; fi
stuck_case "dry run"                                               none DRY_RUN=true
if grep -q 'would re-arm' "$TMP/last-summary"; then ok "dry run says what it would re-arm"
else bad "dry run says what it would re-arm" "$(cat "$TMP/last-summary")"; fi
stuck_case "still stuck after its one re-arm"                      none marker="$SHA"
if grep -q 'Needs a person' "$TMP/last-summary"; then ok "a PR still stuck after its re-arm is flagged for a person"
else bad "a PR still stuck after its re-arm is flagged for a person" "$(cat "$TMP/last-summary")"; fi

echo
# Same harness checks as followup.test.sh: run under `bash -e`, and the step
# declares no `shell:` that would add pipefail in production.
# shellcheck disable=SC2016  # a literal $TMP in the pattern
if grep -nE 'bash +"\$TMP/' "$0" >/dev/null; then
  bad "extracted step runs under an aborting shell" "add -e to the runner"
else ok "extracted step runs under an aborting shell, as GitHub does"; fi
if [ -s "$TMP/sweep.sh.shell" ]; then
  bad "shell mismatch" "the step now declares a shell:, so GitHub adds pipefail — add it to the runner"
else ok "no shell: override, so -e alone matches production"; fi

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
