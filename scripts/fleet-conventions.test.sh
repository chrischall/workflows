#!/usr/bin/env bash
# Checks on docs/fleet-conventions.md, the doc repo CLAUDE.md files point at
# instead of restating rules.
#
# What it guards:
#   - the canonical sections repos link to by heading keep existing, so a
#     rename cannot silently strand ~20 repos' "see fleet-conventions" pointers;
#   - the "files that carry the version" list matches the extra-files the
#     rollout template actually renders, so the doc cannot drift from the
#     config it describes;
#   - the cross-links to mcp-fleet-builder and the centralization brief exist;
#   - the shared actions and CI/release modes added in the 2026-12
#     centralization are documented;
#   - the stale "only these 4 repos run versionSyncTest" claim stays gone.
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
DOC="$HERE/docs/fleet-conventions.md"
TEMPLATE="$HERE/templates/release-please-config.json"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

has() { grep -qF -- "$1" "$DOC"; }

# section <heading line>: the body under that exact heading, up to the next
# heading of the same or higher level.
section() {
  awk -v h="$1" '
    $0 == h { on = 1; lvl = index(h, " "); next }
    on && /^#+ / { if (index($0, " ") <= lvl) exit }
    on { print }
  ' "$DOC"
}

# --- A: canonical sections repos link to --------------------------------------
for h in \
  "### Don't hand-bump versions or tags" \
  "### The files that carry the version" \
  "### The version drift guard" \
  "### \`server.json\` description: 100 characters max"; do
  if grep -qxF -- "$h" "$DOC"; then ok "A: heading present: $h"
  else bad "A: heading" "missing exact heading line: $h"; fi
done

# --- B: the version-file list matches the rendered template -------------------
body=$(section "### The files that carry the version")
if [ -n "$body" ]; then ok "B: version-file section has a body"
else bad "B: body" "section is empty or missing"; fi
while IFS=$'\t' read -r path jsonpath; do
  want="\`$path\` \`$jsonpath\`"
  if grep -qF -- "$want" <<<"$body"; then ok "B: lists $path $jsonpath"
  else bad "B: list" "template extra-files entry not in the doc's list: $want"; fi
done < <(jq -r '.packages["."]["extra-files"][] | [.path, .jsonpath] | @tsv' "$TEMPLATE")
for f in package.json src/version.ts .release-please-manifest.json; do
  if grep -qF -- "\`$f\`" <<<"$body"; then ok "B: lists $f"
  else bad "B: list" "$f missing from the version-file list"; fi
done

# --- C: cross-links -----------------------------------------------------------
for link in \
  "https://github.com/chrischall/mcp-utils/blob/main/skills/mcp-fleet-builder/SKILL.md" \
  "https://github.com/chrischall/mcp-utils/blob/main/docs/CENTRALIZATION-2026-12.md"; do
  if has "$link"; then ok "C: links $link"
  else bad "C: link" "missing link: $link"; fi
done

# --- D: the 2026-12 shared building blocks are documented ---------------------
for name in apple-signing apple-signing-cleanup asc-upload apple-build-number \
  report-ci-gated deploy-failure-issue fly-builder-wait play-deploy \
  reusable-fly-deploy.yml reusable-deploy-failure-issue.yml \
  'ci: swift' 'release: library' test-command wait-for-npm mcpb-include \
  pin-policy.sh; do
  if has "$name"; then ok "D: documents $name"
  else bad "D: doc" "fleet-conventions.md never names $name"; fi
done
for a in apple-signing apple-signing-cleanup asc-upload apple-build-number \
  report-ci-gated deploy-failure-issue fly-builder-wait play-deploy; do
  if [ -f "$HERE/.github/actions/$a/action.yml" ]; then ok "D: $a exists"
  else bad "D: exists" "documented action .github/actions/$a does not exist"; fi
done

# --- E: stale claims stay gone ------------------------------------------------
if grep -qE 'Repos with it: `opentable`' "$DOC"; then
  bad "E: stale" "the 4-repo versionSyncTest list is back"
else ok "E: no stale 4-repo versionSyncTest list"; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
