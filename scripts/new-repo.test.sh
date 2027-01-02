#!/usr/bin/env bash
# Unit tests for new-repo.sh, which sets a repo up to the fleet standard and
# says whether it is.
#
# Every gap it covers was silent when duckdojo-mcp had it: no ruleset (two PRs
# merged before CI finished), auto-merge off, a private repo on the public
# auto-merge event, a .mcpbignore, no fleet.json entry. So the case that
# matters most is the one where a check could NOT be made: it must never read
# as OK.
#
# The script runs against stub `gh` and stub sibling scripts, except --files,
# which uses the real rollout.sh.
#
# Usage: bash scripts/new-repo.test.sh
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP:?}"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

R=chrischall/example-mcp
F="$TMP/fleet"; mkdir -p "$F/scripts" "$TMP/bin"
cp -R "$HERE/templates" "$F/"
cp "$HERE/scripts/new-repo.sh" "$F/scripts/" 2>/dev/null
entry() {  # entry <extra JSON>
  jq --arg r "$R" --argjson x "$1" '.repos = [{repo: $r, package_name: "example-mcp", version_files: "src/version.ts"} + $x]' \
    "$HERE/fleet.json" > "$F/fleet.json"
}

cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$LOG"
[ "$1" = api ] || { echo "unexpected gh $*" >&2; exit 9; }
shift; path=""; jqf=""
while [ $# -gt 0 ]; do case "$1" in --jq) jqf="$2"; shift ;; -H) shift ;; --paginate) ;; -X|-f|-F) echo "WRITE" >> "$LOG"; shift ;; *) path="$1" ;; esac; shift; done
out() { if [ -n "$jqf" ]; then printf '%s' "$1" | jq -r "$jqf"; else printf '%s\n' "$1"; fi; }
nf() { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
[ -n "${BROKEN:-}" ] && case "$path" in *$BROKEN*) echo "gh: HTTP 502" >&2; exit 1 ;; esac
case "$path" in
  */actions/organization-secrets*) [ -n "${ORG:-}" ] || { echo "gh: Validation Failed (HTTP 422)" >&2; exit 1; }; out "{\"secrets\":[${ORG_SECRETS:-}]}" ;;
  */actions/secrets*) out "{\"secrets\":[${SECRETS-{\"name\":\"RELEASE_PAT\"\},{\"name\":\"CLAUDE_CODE_OAUTH_TOKEN\"\}}]}" ;;
  repos/chrischall/workflows/contents/fleet.json) printf '%s' "${MAIN_FLEET:-{\"repos\":[{\"repo\":\"chrischall/example-mcp\"\}]\}}" ;;
  */contents/.mcpbignore) [ -n "${IGNOREFILE:-}" ] && out '{}' || nf ;;
  */contents/.github/workflows/ci.yml) [ -n "${NO_CI:-}" ] && nf || out '{}' ;;
  repos/chrischall/example-mcp) out "{\"private\":${PRIVATE:-false},\"owner\":{\"type\":\"${ORG:-User}\"}}" ;;
  *) nf ;;
esac
STUB
chmod +x "$TMP/bin/gh"
# Sibling scripts: log the call, then exit with the code the case asks for.
stubs() {
  for s in rollout ensure-labels update-ruleset; do
    v=$(printf '%s' "$s" | tr 'a-z-' 'A-Z_')
    cat > "$F/scripts/$s.sh" <<STUB
#!/usr/bin/env bash
echo "$s \$*" >> "\$LOG"
echo "\${${v}_SAYS:-$s said so}"
exit "\${${v}_RC:-0}"
STUB
  done
}
run() {  # run <args...> with VAR=val env from the caller
  : > "$TMP/log"
  out=$(PATH="$TMP/bin:$PATH" LOG="$TMP/log" bash "$F/scripts/new-repo.sh" "$@" 2>&1); rc=$?
}
expect() {  # expect <name> <rc> <text in output, or ''>
  if [ "$rc" = "$2" ] && { [ -z "$3" ] || printf '%s' "$out" | grep -qF -- "$3"; }; then ok "$1"
  else bad "$1" "rc=$rc want=$2 text=[$3] out=[$(printf '%s' "$out" | tr '\n' '/' | cut -c1-400)]"; fi
}

echo "── --check ──"
entry '{}'; stubs
run "$R" --check; expect "a repo with nothing wrong passes" 0 "OK"
expect "and names what it cannot check" 0 "Claude GitHub App"
grep -q WRITE "$TMP/log" && bad "--check writes nothing" "$(cat "$TMP/log")" || ok "--check writes nothing"
[ "$(grep -cE '^(rollout|ensure-labels|update-ruleset) .*--(check|audit)' "$TMP/log")" = 3 ] && ok "--check runs all three sibling checks" || bad "--check runs all three sibling checks" "$(cat "$TMP/log")"
ROLLOUT_RC=1 ROLLOUT_SAYS="DRIFT ci.yml" run "$R" --check; expect "drifted files fail, with the detail" 1 "DRIFT ci.yml"
ENSURE_LABELS_RC=1 run "$R" --check; expect "missing labels fail" 1 "labels"
UPDATE_RULESET_RC=1 UPDATE_RULESET_SAYS="auto-merge disabled" run "$R" --check; expect "missing merge protection fails" 1 "auto-merge disabled"
IGNOREFILE=1 run "$R" --check; expect "a .mcpbignore fails" 1 ".mcpbignore"
SECRETS='{"name":"RELEASE_PAT"}' run "$R" --check; expect "a missing secret fails, by name" 1 "CLAUDE_CODE_OAUTH_TOKEN"
SECRETS='{"name":"RELEASE_PAT"}' ORG=Organization ORG_SECRETS='{"name":"CLAUDE_CODE_OAUTH_TOKEN"}' run "$R" --check; expect "an organization secret counts" 0 "OK"
MAIN_FLEET='{"repos":[]}' run "$R" --check; expect "an entry not on workflows main yet fails" 1 "not merged"
PRIVATE=true run "$R" --check; expect "a private repo on the public event fails" 1 "pull_request_target"
entry '{"auto_merge_event":"pull_request_target"}'
PRIVATE=true run "$R" --check; expect "a private repo on pull_request_target passes" 0 "OK"
run "$R" --check; expect "a public repo on pull_request_target fails" 1 "auto_merge_event"
entry '{}'
ROLLOUT_RC=1 IGNOREFILE=1 run "$R" --check; [ "$(printf '%s\n' "$out" | grep -c '^GAP')" = 2 ] && ok "every gap is listed, not just the first" || bad "every gap is listed, not just the first" "$out"

echo "── Could not check is never OK ──"
ROLLOUT_RC=2 run "$R" --check; expect "unreadable files exit 2" 2 "UNKNOWN"
ENSURE_LABELS_RC=2 run "$R" --check; expect "unreadable labels exit 2" 2 "UNKNOWN"
UPDATE_RULESET_RC=1 UPDATE_RULESET_SAYS="$R: ERROR reading settings or rulesets" run "$R" --check; expect "unreadable rulesets exit 2" 2 "UNKNOWN"
for p in .mcpbignore actions/secrets workflows/contents/fleet.json; do
  BROKEN="$p" run "$R" --check; expect "a failed read of $p exits 2" 2 "UNKNOWN"
done
BROKEN="$R" run "$R" --check; expect "an unreadable repo exits 2" 2 ""
run chrischall/nope-mcp --check; expect "a repo with no fleet.json entry is refused" 2 "fleet.json"

echo "── --settings ──"
run "$R" --settings; expect "applies labels and merge protection" 0 ""
grep -qx "ensure-labels $R" "$TMP/log" && grep -qx "update-ruleset $R --execute" "$TMP/log" && ok "through the sibling scripts" || bad "through the sibling scripts" "$(cat "$TMP/log")"
NO_CI=1 run "$R" --settings; expect "refuses before ci.yml is on the default branch" 2 "push"
grep -qE "^(ensure-labels|update-ruleset)" "$TMP/log" && bad "and changes nothing" "$(cat "$TMP/log")" || ok "and changes nothing"
BROKEN=ci.yml run "$R" --settings; expect "an unreadable ci.yml stops it too" 2 ""
grep -qE "^(ensure-labels|update-ruleset)" "$TMP/log" && bad "with nothing changed" "$(cat "$TMP/log")" || ok "with nothing changed"
ENSURE_LABELS_RC=1 run "$R" --settings; expect "a failed label write is not swallowed" 1 ""

echo "── --files (real rollout.sh) ──"
cp "$HERE/scripts/rollout.sh" "$F/scripts/rollout.sh"
D="$TMP/checkout"; mkdir -p "$D"; echo keep > "$D/README.md"
run "$R" --files "$D"; expect "writes the generated files" 0 ".github/workflows/ci.yml"
[ -f "$D/.github/workflows/auto-merge.yml" ] && [ -f "$D/release-please-config.json" ] && [ "$(cat "$D/README.md")" = keep ] && ok "into the checkout, leaving other files alone" || bad "into the checkout, leaving other files alone" "$(find "$D" -type f)"
run "$R" --files "$D"; expect "is safe to run again" 0 ""
echo "# mine" >> "$D/.github/workflows/ci.yml"
run "$R" --files "$D"; expect "refuses to overwrite a file that differs" 1 ".github/workflows/ci.yml"
grep -q "# mine" "$D/.github/workflows/ci.yml" && ok "and leaves it as it was" || bad "and leaves it as it was" "overwritten"
D2="$TMP/checkout2"; mkdir -p "$D2"
PRIVATE=true run "$R" --files "$D2"; expect "stops on the wrong auto-merge event" 1 "pull_request_target"
[ -z "$(ls -A "$D2")" ] && ok "before writing anything" || bad "before writing anything" "$(ls -A "$D2")"
run "$R" --files "$TMP/nowhere"; expect "a missing checkout is an error" 2 ""
run "$R"; expect "no mode prints the order of the steps" 0 "--settings"
run "$R" --execute; expect "an unknown mode is refused" 2 "usage"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
