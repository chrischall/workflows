#!/usr/bin/env bash
# Unit tests for stub-edit-check.sh and for how reusable-pr-auto-review.yml
# reports it.
#
# Both halves fail quietly. A check that misses an edit looks the same as a
# clean PR, and a check that cries wolf on every rollout PR gets ignored. The
# verdict half must never lose or block a review: it only adds one nit.
#
# Real git repos, the real rollout.sh and a fixture fleet.json; no network.
#
# Usage: bash scripts/stub-edit-check.test.sh
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
WF="$HERE/.github/workflows/reusable-pr-auto-review.yml"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# --- a fleet of one repo, rendered by the real script -----------------------
FLEET="$TMP/fleet"; mkdir -p "$FLEET"
cp -R "$HERE/scripts" "$HERE/templates" "$FLEET/"
REPO=chrischall/example-mcp
jq --arg r "$REPO" '.repos = [{repo: $r, package_name: "example-mcp", version_files: "src/version.ts"}]' \
  "$HERE/fleet.json" > "$FLEET/fleet.json"
CHECK="$FLEET/scripts/stub-edit-check.sh"

W="$TMP/repo"; mkdir -p "$W"; cd "$W" || exit 1
git init -q -b main; git config user.name t; git config user.email t@example.com; git config commit.gpgsign false
bash "$FLEET/scripts/rollout.sh" "$REPO" --render "$W" >/dev/null 2>&1
mkdir -p src; echo one > src/index.ts
git add -A; git commit -qm base; BASE=$(git rev-parse HEAD)
[ -f .github/workflows/ci.yml ] && [ -f release-please-config.json ] \
  || { echo "FAIL: fixture did not render"; exit 1; }

# check_case <name> <expected stdout> <commands that edit the tree>
check_case() {
  git checkout -q -B pr "$BASE"
  eval "$3"
  git add -A; git commit -q --allow-empty -m edit
  local got rc; got=$(bash "$CHECK" "${CASE_REPO:-$REPO}" "$BASE" 2>"$TMP/err"); rc=$?
  if [ "$rc" = 0 ] && [ "$got" = "$2" ]; then ok "$1"
  else bad "$1" "rc=$rc got=[$got] want=[$2] err=[$(head -2 "$TMP/err")]"; fi
}

echo "── What counts as a generated-file edit ──"
check_case "an ordinary change says nothing" "" 'echo two > src/index.ts'
check_case "a hand-edited stub is named" ".github/workflows/ci.yml" 'echo "# mine" >> .github/workflows/ci.yml'
check_case "several are all named, in a stable order" \
  "$(printf '.github/dependabot.yml\n.github/workflows/ci.yml')" \
  'echo "# b" >> .github/workflows/ci.yml; echo "# a" >> .github/dependabot.yml'
check_case "a deleted stub is named" ".github/workflows/claude.yml" 'git rm -q .github/workflows/claude.yml'
check_case "a workflow fleet.json does not render says nothing" "" 'echo "name: x" > .github/workflows/own.yml'
check_case "JSON in another key order says nothing" "" \
  'jq "to_entries|reverse|from_entries" release-please-config.json > t && mv t release-please-config.json'
check_case "JSON with another value is named" "release-please-config.json" \
  'jq ".packages[\".\"][\"package-name\"]=\"other\"" release-please-config.json > t && mv t release-please-config.json'
check_case "a missing final newline says nothing" "" \
  'printf "%s" "$(cat .github/workflows/ci.yml)" > t && mv t .github/workflows/ci.yml'
CASE_REPO=chrischall/not-listed check_case "a repo outside fleet.json says nothing" "" 'echo "# mine" >> .github/workflows/ci.yml'

# A sync PR: the repo's copy was stale and the PR brings it to the render.
git checkout -q -B stale "$BASE"; echo "# old" >> .github/workflows/ci.yml; git commit -qam stale; STALE=$(git rev-parse HEAD)
git checkout -q "$BASE" -- .github/workflows/ci.yml; git commit -qam sync
got=$(bash "$CHECK" "$REPO" "$STALE" 2>/dev/null)
[ -z "$got" ] && ok "a sync PR that restores the render says nothing" || bad "a sync PR that restores the render says nothing" "$got"

# main moved on after the branch was cut: its edits are not this PR's.
git checkout -q -B moved "$BASE"; echo "# main" >> .github/workflows/ci.yml; git commit -qam main; MOVED=$(git rev-parse HEAD)
git checkout -q -B pr "$BASE"; echo two > src/index.ts; git commit -qam edit
got=$(bash "$CHECK" "$REPO" "$MOVED" 2>/dev/null)
[ -z "$got" ] && ok "a change made on the base branch is not blamed on the PR" || bad "a change made on the base branch is not blamed on the PR" "$got"

# A render that breaks must be an error, never "nothing edited".
mv "$FLEET/templates" "$FLEET/templates.off"
git checkout -q -B pr "$BASE"; echo "# mine" >> .github/workflows/ci.yml; git commit -qam edit
if bash "$CHECK" "$REPO" "$BASE" >/dev/null 2>&1; then bad "a failed render exits non-zero" "exit 0"; else ok "a failed render exits non-zero"; fi
mv "$FLEET/templates.off" "$FLEET/templates"
if bash "$CHECK" "$REPO" 0000000000000000000000000000000000000000 >/dev/null 2>&1; then
  bad "an unreadable base exits non-zero" "exit 0"; else ok "an unreadable base exits non-zero"; fi
cd "$HERE" || exit 1

# --- the workflow's two steps, extracted from the shipped YAML ---------------
ruby -ryaml -e '
  steps = YAML.load_file(ARGV[0])["jobs"]["review"]["steps"]
  find = ->(n) { steps.find { |s| s["name"] == n } or abort("no step: #{n}") }
  edit = find.("Check for edits to fleet-generated files")
  File.write(ARGV[1] + "/edit.sh", edit["run"])
  File.write(ARGV[1] + "/meta", [edit["continue-on-error"], edit["timeout-minutes"], edit["id"]].join(" "))
  File.write(ARGV[1] + "/env", (edit["env"] || {}).to_s)
  v = find.("Post verdict to PR")
  File.write(ARGV[1] + "/verdict.sh", v["run"])
  File.write(ARGV[1] + "/venv", v["env"]["STUB_EDITS"].to_s)
' "$WF" "$TMP" || { echo "FAIL: could not extract steps from $WF"; exit 1; }

echo "── The step can never cost a review ──"
[ "$(cat "$TMP/meta")" = "true 3 stubedit" ] && ok "continue-on-error, with a time limit" || bad "continue-on-error, with a time limit" "$(cat "$TMP/meta")"
grep -q 'secrets\.' "$TMP/env" && bad "the step is given no secret" "$(cat "$TMP/env")" || ok "the step is given no secret"
[ "$(cat "$TMP/venv")" = '${{ steps.stubedit.outputs.files }}' ] && ok "the verdict step reads the step's output" || bad "the verdict step reads the step's output" "$(cat "$TMP/venv")"

# The clone is replaced by the fixture fleet, or made to fail.
mkdir -p "$TMP/gitbin"; REAL_GIT=$(command -v git)
cat > "$TMP/gitbin/git" <<STUB
#!/usr/bin/env bash
if [ "\$1" = clone ]; then [ -n "\${CLONE_FAILS:-}" ] && exit 128; cp -R "$FLEET" "\${@: -1}"; exit; fi
exec "$REAL_GIT" "\$@"
STUB
chmod +x "$TMP/gitbin/git"
run_edit() { : > "$TMP/out"; mkdir -p "$TMP/rt"
  (cd "$W" && PATH="$TMP/gitbin:$PATH" GITHUB_OUTPUT="$TMP/out" RUNNER_TEMP="$TMP/rt" REPO="$REPO" BASE_SHA="$BASE" bash -e "$TMP/edit.sh" >"$TMP/log" 2>&1); }
run_edit; rc=$?
[ "$rc" = 0 ] && grep -qx 'files=.github/workflows/ci.yml' "$TMP/out" && ok "outputs the edited file" || bad "outputs the edited file" "rc=$rc $(cat "$TMP/out" "$TMP/log")"
[ -z "$(ls -A "$TMP/rt")" ] && ok "leaves nothing behind in RUNNER_TEMP" || bad "leaves nothing behind in RUNNER_TEMP" "$(ls -A "$TMP/rt")"
CLONE_FAILS=1 run_edit; rc=$?
[ "$rc" = 0 ] && ! grep -q '^files=.' "$TMP/out" && grep -q '::warning::' "$TMP/log" && ok "a failed clone warns and passes" || bad "a failed clone warns and passes" "rc=$rc $(cat "$TMP/out" "$TMP/log")"

echo "── The verdict ──"
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in body=*) printf '%s' "${a#body=}" > "$POSTED" ;; esac; done
case "$*" in *"-X POST"*) echo 1 ;; esac
exit 0
STUB
chmod +x "$TMP/bin/gh"
# verdict <OUT json> <STUB_EDITS> [VAR=value...] -> $V, $HF, $F (filtered JSON), $POSTED
verdict() {
  local o="$1" s="$2"; shift 2
  export POSTED="$TMP/posted"; : > "$POSTED"; : > "$TMP/vout"
  env PATH="$TMP/bin:$PATH" GITHUB_OUTPUT="$TMP/vout" GH_TOKEN=x PR=5 REPO="$REPO" OUT="$o" STUB_EDITS="$s" \
    VIOLATIONS="" UNPARSEABLE="" EXEC_FILE="" EVENT=pull_request HEAD_SHA=abcdef1234 \
    WORKFLOW_REF="$REPO/.github/workflows/pr-auto-review.yml@x" "$@" bash -e "$TMP/verdict.sh" >"$TMP/vlog" 2>&1
  V=$(sed -n 's/^verdict=//p' "$TMP/vout"); HF=$(sed -n 's/^has_findings=//p' "$TMP/vout")
  F=$(sed -n '/^filtered_output<</,/^FILTERED_EOF$/p' "$TMP/vout" | sed '1d;$d')
}
want() { [ "$2" = "$3" ] && ok "$1" || bad "$1" "got=[$2] want=[$3] log=[$(tail -2 "$TMP/vlog")]"; }
P='{"verdict":"pass","summary":"fine","review":"r","important_findings":[],"nits":[]}'
E='.github/workflows/ci.yml'
verdict "$P" "";   want "no edit: pass is untouched" "$V $HF $(jq -r '.nits|length' <<<"$F")" "pass false 0"
grep -q 'fleet\.json' "$POSTED" && bad "no edit: the comment does not mention it" "$(cat "$POSTED")" || ok "no edit: the comment does not mention it"
verdict "$P" "$E"; want "an edit turns pass into warn, with one nit" "$V $HF $(jq -r '.nits|length' <<<"$F")" "warn true 1"
jq -r '.nits[0]' <<<"$F" | grep -q "$E.*fleet.json" && ok "the nit names the file and the remedy" || bad "the nit names the file and the remedy" "$F"
grep -q 'fleet\.json' "$POSTED" && ok "the comment says so" || bad "the comment says so" "$(cat "$POSTED")"
verdict '{"verdict":"warn","summary":"s","important_findings":[],"nits":["other"]}' "$E"
want "the model's own nits are kept" "$V $(jq -r '.nits|length' <<<"$F")" "warn 2"
verdict '{"verdict":"fail","summary":"s","important_findings":["bug"],"nits":[]}' "$E"
want "fail stays fail" "$V $(jq -r '.important_findings[0]' <<<"$F")" "fail bug"
verdict '{"verdict":"pass","summary":"s"}' "$E"; want "missing arrays are tolerated" "$V $(jq -r '.nits|length' <<<"$F")" "warn 1"
verdict "" "$E"; want "no model output: still no verdict" "$V" ""
verdict "" "$E" UNPARSEABLE=line3; want "a synthesized fail stays fail" "$V" "fail"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
