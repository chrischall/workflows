#!/usr/bin/env bash
# Unit tests for what mcp-publish puts INSIDE a published skill: the `Package
# skill` step (.skill release artifact) and the `Publish skill to ClawHub` step.
#
# Both steps are extracted from the shipped YAML at run time (same technique as
# skill-resolve.test.sh / mcpb-stage.test.sh); `npx` is stubbed with ClawHub's
# own plugin check, so a folder the real CLI refuses is refused here too.
#
# Why this exists: a skill under skills/<name>/ owns its directory, so both
# steps shipped the whole directory. Under packages/<pkg>/ the directory is the
# npm package. Of gogcli-mcp's 23 skills ClawHub refused 20 ("This looks like a
# plugin" — .claude-plugin/plugin.json), the step is continue-on-error so the
# release stayed green, and each .skill carried the server bundle, src and tests.
#
# Usage: bash scripts/skill-stage.test.sh
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
ACTION_DIR="$HERE/.github/actions/mcp-publish"
# Not cleaned up on exit: fleet rule — no `rm -rf` on a variable path.
TMP="$(mktemp -d)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }

for s in "Package skill:package" "Publish skill to ClawHub:clawhub"; do
  ruby -ryaml -e '
    a = YAML.load_file(ARGV[0])
    step = (a["runs"]["steps"] || []).find { |s| s["name"] == ARGV[2] }
    abort("could not find `#{ARGV[2]}` step") unless step
    File.write(ARGV[1], step["run"])
  ' "$ACTION_DIR/action.yml" "$TMP/${s##*:}.sh" "${s%%:*}" \
    || { echo "FAIL: could not extract ${s%%:*}"; exit 1; }
done

mkdir -p "$TMP/bin"
cat > "$TMP/bin/npx" <<'STUB'
#!/usr/bin/env bash
# npx --yes clawhub@X login … | npx --yes clawhub@X publish <dir> … --slug <s> …
case "$3" in login) exit 0 ;; publish) ;; *) echo "unexpected npx: $*" >&2; exit 97 ;; esac
dir="$4"; slug=""
while [ $# -gt 0 ]; do [ "$1" = --slug ] && slug="$2"; shift; done
for m in openclaw.plugin.json .codex-plugin/plugin.json .claude-plugin/plugin.json .cursor-plugin/plugin.json; do
  [ -f "$dir/$m" ] && { echo 'Error: This looks like a plugin.' >&2; exit 1; }
done
[ -f "$dir/SKILL.md" ] || { echo 'Error: SKILL.md required' >&2; exit 1; }
[ "$slug" = "${FAIL_SLUG:-}" ] && exit 1
( cd "$dir" && find . -type f | sed 's#^\./##' | LC_ALL=C sort | tr '\n' ' ' ) > "$HUB/$slug"
STUB
chmod +x "$TMP/bin/npx"
export PATH="$TMP/bin:$PATH"

CASE=0
new_repo() { CASE=$((CASE+1)); R="$TMP/case$CASE"; mkdir -p "$R/repo" "$R/hub" "$R/runner"; : > "$R/skills.tsv"; }
f() { mkdir -p "$(dirname "$R/repo/$1")"; echo x > "$R/repo/$1"; }
skill() { f "$1"; printf '%s\t%s\n' "$1" "$2" >> "$R/skills.tsv"; }
run() { # sets RC and OUT
  OUT="$( cd "$R/repo" && HUB="$R/hub" SKILLS_TSV="$R/skills.tsv" SKILL_COUNT=1 VERSION=1.2.3 \
    CLAWHUB_TOKEN=t RUNNER_TEMP="$R/runner" GITHUB_ACTION_PATH="$ACTION_DIR" \
    bash --noprofile --norc -e -o pipefail "$TMP/$1.sh" 2>&1 )"; RC=$?
}
hub() { cat "$R/hub/$1" 2>/dev/null; }
zipped() { python3 -c '
import sys, zipfile
print("".join(n + " " for n in sorted(zipfile.ZipFile(sys.argv[1]).namelist())), end="")' "$R/repo/$1-1.2.3.skill" 2>/dev/null; }

# --- A workspace package: the directory is the package, not the skill.
new_repo
skill packages/a-mcp/SKILL.md a-mcp
for x in package.json .claude-plugin/plugin.json .mcp.json dist/index.js src/index.ts tests/a.test.ts \
         node_modules/dep/index.js references/api.md assets/t.txt scripts/go.sh; do f "packages/a-mcp/$x"; done
WANT="SKILL.md assets/t.txt references/api.md scripts/go.sh "
run clawhub
eq "ClawHub accepts a plugin-shaped package's skill" 0 "$RC"
eq "ClawHub gets only the package's skill files" "$WANT" "$(hub a-mcp)"
run package
eq "packaging a workspace skill succeeds" 0 "$RC"
eq ".skill holds only the package's skill files" \
   "a-mcp/SKILL.md a-mcp/assets/t.txt a-mcp/references/api.md a-mcp/scripts/go.sh " "$(zipped a-mcp)"

# --- skills/<name>/ still owns its whole directory, whatever it is called.
new_repo
skill skills/alpha/SKILL.md alpha
for x in references/r.md bin/run.sh notes.md .hidden; do f "skills/alpha/$x"; done
f package.json; f .claude-plugin/plugin.json
run clawhub
eq "a skills/*/ skill publishes its whole directory" ".hidden SKILL.md bin/run.sh notes.md references/r.md " "$(hub alpha)"
run package
eq "a skills/*/ .skill holds its whole directory" \
   "alpha/.hidden alpha/SKILL.md alpha/bin/run.sh alpha/notes.md alpha/references/r.md " "$(zipped alpha)"

# --- A root SKILL.md has no directory of its own — that is the repo.
new_repo
skill SKILL.md my-repo; f package.json; f references/r.md; f .claude-plugin/plugin.json
run clawhub; eq "a root skill publishes SKILL.md alone" "SKILL.md " "$(hub my-repo)"
run package; eq "a root .skill holds SKILL.md alone" "my-repo/SKILL.md " "$(zipped my-repo)"

# --- One refusal must not stop the rest, and must still fail the step.
new_repo
skill packages/a-mcp/SKILL.md a-mcp; skill packages/b-mcp/SKILL.md b-mcp
f packages/a-mcp/package.json; f packages/b-mcp/package.json
FAIL_SLUG=a-mcp; export FAIL_SLUG; run clawhub; unset FAIL_SLUG
eq "a failed skill fails the step" 1 "$RC"
eq "skills after a failed one still publish" "SKILL.md " "$(hub b-mcp)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
