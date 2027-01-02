#!/usr/bin/env bash
# Name the fleet-generated files a PR leaves different from what fleet.json
# renders, one per line. Nothing printed means nothing to say.
#
# A stub edited in its own repo works until the next rollout regenerates it
# from fleet.json and reverts it (#76). The daily drift sweep finds that a day
# later; this finds it in the PR that does it (mcp-marketplace#117, #427).
#
# Usage: scripts/stub-edit-check.sh <owner/repo> <base-sha>
# Run from the PR's checkout. It reads commits, never the worktree or the
# network, and runs nothing from the PR. Names come from the render, so a
# hostile path in a PR is never printed.
#
# Exit 0 = checked (or the repo is not in fleet.json); anything else = could
# not find out, which must not be read as "no edits".
set -euo pipefail

REPO="${1:?usage: stub-edit-check.sh <owner/repo> <base-sha>}"
BASE="${2:?usage: stub-edit-check.sh <owner/repo> <base-sha>}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"

LISTED=$(jq -r --arg r "$REPO" 'any(.repos[]; .repo == $r)' "$HERE/fleet.json")
[ "$LISTED" = true ] || exit 0

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

# From the merge base, so a change that landed on the base branch after this
# one was cut is not blamed on the PR.
FROM=$(git merge-base "$BASE" HEAD)
git diff --name-only --no-renames "$FROM" HEAD > "$WORK/changed"

bash "$HERE/scripts/rollout.sh" "$REPO" --render "$WORK/want" >/dev/null
(cd "$WORK/want" && find . -type f | sed 's|^\./||' | sort) > "$WORK/names"
[ -s "$WORK/names" ] || { echo "nothing rendered for $REPO" >&2; exit 1; }

while IFS= read -r name; do
  grep -qxF -- "$name" "$WORK/changed" || continue
  want=$(cat "$WORK/want/$name")
  if got=$(git show "HEAD:$name" 2>/dev/null); then
    # Same comparison as rollout.sh --check: `$(...)` drops trailing newlines,
    # and JSON is compared by content rather than key order.
    [ "$got" = "$want" ] && continue
    if [ "${name##*.}" = json ] &&
       g=$(printf '%s' "$got" | jq -S . 2>/dev/null) &&
       w=$(printf '%s' "$want" | jq -S . 2>/dev/null) &&
       [ "$g" = "$w" ]; then
      continue
    fi
  fi
  printf '%s\n' "$name"
done < "$WORK/names"
