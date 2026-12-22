#!/usr/bin/env bash
# Copy the files that make up one skill into an empty directory. Both the .skill
# artifact and the ClawHub publish are built from it, so they cannot disagree.
#
# Usage: stage-skill.sh <path/to/SKILL.md> <stage-dir>   (run from the repo root)
#
#   SKILL.md                 the file alone: its directory is the repo
#   <dir>/ with package.json SKILL.md plus references/, scripts/, assets/: the
#                            directory is an npm package, and shipping it whole
#                            put the server bundle, src and tests in the .skill
#                            and made ClawHub refuse it as a plugin
#   any other <dir>/         the whole directory: SKILL.md points at its files
set -euo pipefail

SKILL_MD="${1:?usage: stage-skill.sh <path/to/SKILL.md> <stage-dir>}"
STAGE="${2:?usage: stage-skill.sh <path/to/SKILL.md> <stage-dir>}"
SRC="$(dirname "$SKILL_MD")"
mkdir -p "$STAGE"

if [ "$SRC" = "." ]; then
  cp "$SKILL_MD" "$STAGE/SKILL.md"
elif [ -f "$SRC/package.json" ]; then
  cp "$SKILL_MD" "$STAGE/SKILL.md"
  for d in references scripts assets; do
    if [ -d "$SRC/$d" ]; then cp -R "$SRC/$d" "$STAGE/"; fi
  done
else
  cp -R "$SRC/." "$STAGE/"
fi
