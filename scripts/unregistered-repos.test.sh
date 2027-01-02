#!/usr/bin/env bash
# Unit tests for unregistered-repos.sh. A repo that runs the fleet pipeline but
# is missing from fleet.json gets no drift check, no rollout and no full
# ruleset audit, and nothing says so. The dangerous failure is a partial list
# read as "none": a token that cannot see a repo, or a failed page.
#
# Usage: bash scripts/unregistered-repos.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP:?}"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
mkdir -p "$TMP/f/scripts" "$TMP/bin"
cp "$HERE/scripts/unregistered-repos.sh" "$TMP/f/scripts/" 2>/dev/null
echo '{"repos":[{"repo":"o/listed"},{"repo":"other/x"}]}' > "$TMP/f/fleet.json"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ -n "${GH_FAILS:-}" ] && { echo "HTTP 502" >&2; exit 1; }
while [ $# -gt 0 ]; do [ "$1" = --jq ] && f="$2"; shift; done
printf '%s' "$NODES" | jq -c '{data:{repositoryOwner:{repositories:{nodes:.}}}}' | jq -r "$f"
STUB
chmod +x "$TMP/bin/gh"
S='"object":{"text":"uses: chrischall/workflows/.github/workflows/reusable-pr-auto-review.yml@main"}'
L="{\"nameWithOwner\":\"o/listed\",\"isArchived\":false,$S}"
t() {  # t <name> <want rc> <want stdout> <nodes>
  got=$(NODES="$4" PATH="$TMP/bin:$PATH" GITHUB_REPOSITORY=o/workflows bash "$TMP/f/scripts/unregistered-repos.sh" o 2>"$TMP/err"); rc=$?
  if [ "$rc" = "$2" ] && [ "$got" = "$3" ]; then ok "$1"; else bad "$1" "rc=$rc got=[$got] err=[$(head -2 "$TMP/err")]"; fi
}
t "a registered repo is not reported" 0 "" "[$L]"
t "a repo on the pipeline but not listed is" 1 "o/new" "[$L,{\"nameWithOwner\":\"o/new\",\"isArchived\":false,$S}]"
t "a repo without the pipeline is not" 0 "" "[$L,{\"nameWithOwner\":\"o/tool\",\"isArchived\":false,\"object\":null}]"
t "nor one with its own review workflow" 0 "" "[$L,{\"nameWithOwner\":\"o/own\",\"isArchived\":false,\"object\":{\"text\":\"run: echo\"}}]"
t "nor an archived one" 0 "" "[$L,{\"nameWithOwner\":\"o/old\",\"isArchived\":true,$S}]"
t "nor this repo itself" 0 "" "[$L,{\"nameWithOwner\":\"o/workflows\",\"isArchived\":false,$S}]"
t "a list that omits a registered repo is not trusted" 2 "" "[]"
GH_FAILS=1 t "a failed read is not 'none'" 2 "" "[$L]"

# The daily sweep reports it, in its own issue, and never changes the colour.
ruby -ryaml -e '
  s = YAML.load_file(ARGV[0])["jobs"]["check"]["steps"].find { |x| x["name"] =~ /not in fleet.json/ } or abort("no step")
  File.write(ARGV[1], s["run"]); puts s["if"]
' "$HERE/.github/workflows/fleet-drift.yml" "$TMP/step.sh" > "$TMP/if" || { echo "FAIL: no step in fleet-drift.yml"; exit 1; }
grep -q '!cancelled()' "$TMP/if" && ok "the step runs even when drift failed the job" || bad "the step runs even when drift failed the job" "$(cat "$TMP/if")"
mkdir -p "$TMP/w/scripts"; cp "$TMP/f/fleet.json" "$TMP/w/"; jq '.defaults={pat_secret:"RELEASE_PAT"} | .repos=[{repo:"o/listed"}]' "$TMP/f/fleet.json" > "$TMP/w/fleet.json"
cat > "$TMP/w/scripts/unregistered-repos.sh" <<'STUB'
#!/usr/bin/env bash
[ "$GH_TOKEN" = pat ] || exit 2
[ -n "${SAYS:-}" ] && echo "$SAYS"; exit "${SRC:-0}"
STUB
chmod +x "$TMP/w/scripts/unregistered-repos.sh"; mkdir -p "$TMP/bin2"
cat > "$TMP/bin2/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in api) [ -n "${OPEN:-}" ] && echo "$OPEN"; exit 0 ;; issue) echo "$*" >> "$CALLS" ;; esac
STUB
chmod +x "$TMP/bin2/gh"
step() { : > "$TMP/calls"; (cd "$TMP/w" && env CALLS="$TMP/calls" PATH="$TMP/bin2:$PATH" RELEASE_PAT=pat GH_TOKEN=job GITHUB_REPOSITORY=o/workflows GITHUB_SERVER_URL=u GITHUB_RUN_ID=1 GITHUB_STEP_SUMMARY=/dev/null "$@" bash -e "$TMP/step.sh" >"$TMP/slog" 2>&1); rc=$?; }
s() { if [ "$rc" = 0 ] && grep -q "$2" "$TMP/calls"; then ok "$1"; else bad "$1" "rc=$rc calls=[$(cat "$TMP/calls")] log=[$(tail -3 "$TMP/slog")]"; fi; }
q() { if [ "$rc" = 0 ] && [ ! -s "$TMP/calls" ]; then ok "$1"; else bad "$1" "rc=$rc calls=[$(cat "$TMP/calls")]"; fi; }
step SRC=1 SAYS=o/new;         s "opens an issue" "^issue create"
step SRC=1 SAYS=o/new OPEN=7;  s "updates the open one" "^issue edit 7"
step OPEN=7;                   s "closes it once clean" "^issue close 7"
step SRC=2 OPEN=7;             q "leaves it open when the list could not be read"
step RELEASE_PAT= OPEN=7;      q "and when there is no token"
step X=1;                      q "says nothing when there is nothing"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
