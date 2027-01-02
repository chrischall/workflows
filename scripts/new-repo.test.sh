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
  */contents/package.json) [ -n "${PKG:-}" ] && printf '%s' "$PKG" || nf ;;
  */contents/.mcpbignore) [ -n "${IGNOREFILE:-}" ] && out '{}' || nf ;;
  */contents/.github/workflows/ci.yml) [ -n "${NO_CI:-}" ] && nf || out '{}' ;;
  repos/chrischall/example-mcp) out "{\"private\":${PRIVATE:-false},\"owner\":{\"type\":\"${ORG:-User}\"}}" ;;
  *) nf ;;
esac
STUB
chmod +x "$TMP/bin/gh"

# A small npm with state in $NPM_DIR: versions (one per line; no file = the
# package does not exist), staged (versions awaiting approval), trust (ids),
# by (who published the latest). It enforces the order npm does.
cat > "$TMP/bin/npm" <<'STUB'
#!/usr/bin/env bash
echo "npm $*" >> "$LOG"
d="$NPM_DIR"
[ -n "${NPM_BROKEN:-}" ] && case "$*" in $NPM_BROKEN*) echo "npm error code E500" >&2; exit 1 ;; esac
case "$1 $2" in
  "--version ") echo "${NPM_V:-11.21.3}" ;;
  "whoami "*) [ -z "${LOGGED_OUT:-}" ] && echo owner || exit 1 ;;
  "view "*)
    [ -f "$d/versions" ] || { echo '{"error":{"code":"E404"}}'; exit 1; }
    jq -n --rawfile v "$d/versions" --arg by "$(cat "$d/by" 2>/dev/null || echo owner)" --arg m "${MAINTAINER:-owner}" \
      '{versions: ($v | split("\n") | map(select(. != ""))), maintainers: ["\($m) <a@example.com>"], _npmUser: "\($by) <a@example.com>"}' ;;
  "stage publish") cp package.json "$d/pkg.json"; ls -A > "$d/files"; echo 0.0.0-stage > "$d/versions"; echo 0.0.0 > "$d/staged" ;;
  "stage list") jq -Rn '[inputs | {id: "11111111-1111-4111-8111-111111111111", version: .}]' < <(cat "$d/staged" 2>/dev/null) ;;
  "stage approve") [ "$3" = 11111111-1111-4111-8111-111111111111 ] || exit 1; cat "$d/staged" >> "$d/versions"; rm "$d/staged" ;;
  "trust list") while read -r id repo; do printf '\n\033[0mtype\033[0m: \033[32mgithub\033[39m\r\n\033[1G\033[0Kid: \033[32m%s\033[39m\r\nfile: release-please.yml\r\nrepository: \033[32m%s\033[39m\r\n' "$id" "$repo"; done < <(cat "$d/trust" 2>/dev/null); true ;;
  "trust revoke") id="${4#--id=}"; grep -v "^$id " "$d/trust" > "$d/t2"; mv "$d/t2" "$d/trust" ;;
  "trust github") [ -f "$d/versions" ] || exit 1; echo "new chrischall/example-mcp" >> "$d/trust" ;;
  "access set") echo "$3" > "$d/mfa" ;;
  *) echo "unexpected npm $*" >&2; exit 9 ;;
esac
STUB
chmod +x "$TMP/bin/npm"
npm_state() { # npm_state <versions|-> [trust line] [published by]
  rm -rf "${TMP:?}/npm"; mkdir -p "$TMP/npm"
  [ "$1" = - ] || printf '%s\n' $1 > "$TMP/npm/versions"
  [ -z "${2:-}" ] || echo "$2" > "$TMP/npm/trust"
  [ -z "${3:-}" ] || echo "$3" > "$TMP/npm/by"
}
export NPM_DIR="$TMP/npm"; npm_state "0.0.0 0.1.0" "" "GitHub Actions"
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

echo "── --check and npm ──"
npm_state -; run "$R" --check; expect "no npm package is a gap" 1 "--npm"
npm_state "0.0.0-stage"; run "$R" --check; expect "a placeholder alone is a gap" 1 "--npm"
npm_state "0.0.0-stage 0.0.0"; run "$R" --check; expect "a package awaiting 0.1.0 is set up, with the 2-day limit" 0 "2 days"
npm_state "0.0.0 0.1.0" "" "GitHub Actions"; run "$R" --check; expect "a release by GitHub Actions proves the trusted publisher" 0 "OK"
printf '%s' "$out" | grep -q "trusted publisher" && bad "so it is no longer listed as unchecked" "$out" || ok "so it is no longer listed as unchecked"
NPM_BROKEN=view run "$R" --check; expect "an unreadable registry exits 2" 2 "UNKNOWN"
npm_state -; PKG='{"name":"example-mcp","private":true}' run "$R" --check; expect "nor does a private package" 0 "OK"
PKG='{"name":"@scope/example-mcp"}' run "$R" --check; expect "the name is package.json's, which can differ from fleet.json's" 1 "@scope/example-mcp"
BROKEN=contents/package.json run "$R" --check; expect "an unreadable package.json exits 2" 2 "UNKNOWN"
entry '{"release":"none"}'; npm_state -; run "$R" --check; expect "a repo that publishes nothing needs no package" 0 "OK"
entry '{}'

echo "── --npm ──"
export NEW_REPO_NO_TTY=ok
npm_state -; run "$R" --npm; expect "creates the package and its trusted publisher" 0 "0.1.0"
[ "$(tr '\n' ' ' < "$TMP/npm/versions")" = "0.0.0-stage 0.0.0 " ] && ok "0.0.0 is staged, then approved" || bad "0.0.0 is staged, then approved" "$(cat "$TMP/npm/versions")"
[ "$(cat "$TMP/npm/trust")" = "new $R" ] && [ "$(cat "$TMP/npm/mfa")" = mfa=publish ] && ok "trust is set and tokens are refused" || bad "trust is set and tokens are refused" "$(cat "$TMP/npm/trust" "$TMP/npm/mfa")"
grep -q -- "trust github example-mcp --repo $R --file release-please.yml --allow-publish" "$TMP/log" && ok "for this repo's release workflow" || bad "for this repo's release workflow" "$(grep trust "$TMP/log")"
[ "$(LC_ALL=C sort "$TMP/npm/files" | tr '\n' ' ')" = "README.md package.json " ] && [ "$(jq -r '.name+" "+.version' "$TMP/npm/pkg.json")" = "example-mcp 0.0.0" ] && ok "no code from the checkout is published" || bad "no code from the checkout is published" "$(cat "$TMP/npm/files")"
npm_state "0.0.0-stage"; echo 0.0.0 > "$TMP/npm/staged"; run "$R" --npm; expect "picks up where an unapproved run stopped" 0 ""
grep -q "stage publish" "$TMP/log" && bad "without staging twice" "$(cat "$TMP/log")" || ok "without staging twice"
npm_state "0.0.0-stage 0.0.0" "old $R"; run "$R" --npm; expect "a re-run before 0.1.0 renews the trusted publisher" 0 ""
[ "$(cat "$TMP/npm/trust")" = "new $R" ] && ok "replacing the one that may have expired" || bad "replacing the one that may have expired" "$(cat "$TMP/npm/trust")"
npm_state "0.0.0" "keep chrischall/other"; run "$R" --npm; grep -q "^keep " "$TMP/npm/trust" && ok "and never another repo's" || bad "and never another repo's" "$(cat "$TMP/npm/trust")"
npm_state "0.0.0 0.1.0" "live $R" "GitHub Actions"; run "$R" --npm; expect "after a release by GitHub Actions it changes nothing" 0 ""
[ "$(cat "$TMP/npm/trust")" = "live $R" ] && ! grep -qE "stage|revoke|access" "$TMP/log" && ok "the working publisher stays" || bad "the working publisher stays" "$(cat "$TMP/log")"
npm_state "1.0.0"; MAINTAINER=someone run "$R" --npm; expect "a name someone else owns is refused" 1 "another"
npm_state -; PKG='{"name":"@scope/example-mcp"}' run "$R" --npm; [ "$(jq -r .name "$TMP/npm/pkg.json")" = @scope/example-mcp ] && grep -q "trust github @scope/example-mcp" "$TMP/log" && ok "creates package.json's name, not fleet.json's" || bad "creates package.json's name, not fleet.json's" "$out"
npm_state -; BROKEN=contents/package.json run "$R" --npm; expect "stops when it cannot tell the name" 2 "package.json"
[ -f "$TMP/npm/versions" ] && bad "before creating anything" "$(cat "$TMP/log")" || ok "before creating anything"
npm_state -; LOGGED_OUT=1 run "$R" --npm; expect "needs an npm login" 2 "npm login"
NPM_V=11.14.0 run "$R" --npm; expect "needs an npm that can stage" 2 "11.15"
NPM_BROKEN=view run "$R" --npm; expect "stops when the registry cannot be read" 2 ""
grep -qE "stage publish" "$TMP/log" && bad "without staging anything" "$(cat "$TMP/log")" || ok "without staging anything"
NPM_BROKEN="stage approve" run "$R" --npm; [ "$rc" != 0 ] && [ ! -f "$TMP/npm/trust" ] && ok "a refused approval stops before trust" || bad "a refused approval stops before trust" "rc=$rc"
printf '%s' "$out" | grep -q "again" && ok "and says to run it again" || bad "and says to run it again" "$out"
entry '{"publish_environment":"npm"}'; npm_state -; run "$R" --npm; grep -q -- "--env npm" "$TMP/log" && ok "passes the publish environment" || bad "passes the publish environment" "$(grep trust "$TMP/log")"
entry '{"release":"none"}'; run "$R" --npm; expect "refuses a repo that publishes nothing" 2 ""
entry '{}'; unset NEW_REPO_NO_TTY; npm_state -; run "$R" --npm </dev/null; expect "needs a terminal for the 2FA prompts" 2 "terminal"
npm_state "0.0.0 0.1.0" "" "GitHub Actions"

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
