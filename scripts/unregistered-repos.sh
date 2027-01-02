#!/usr/bin/env bash
# List an owner's repos that run the fleet review pipeline but are missing from
# fleet.json. Such a repo gets no drift check, no rollout and no ruleset audit,
# and nothing says so (duckdojo-mcp, mixbook-mcp).
#
# Usage: GH_TOKEN=... scripts/unregistered-repos.sh <owner>
# Exit 0 = none, 1 = printed one per line, 2 = could not get a full list.
# Archived repos, forks and this repo itself are not counted.
set -euo pipefail

OWNER="${1:?usage: unregistered-repos.sh <owner>}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SELF="${GITHUB_REPOSITORY:-chrischall/workflows}"

# shellcheck disable=SC2016  # $o and $endCursor are GraphQL variables
if ! seen=$(gh api graphql --paginate -f o="$OWNER" -f query='
  query($o: String!, $endCursor: String) { repositoryOwner(login: $o) {
    repositories(first: 100, after: $endCursor, ownerAffiliations: OWNER, isFork: false) {
      pageInfo { hasNextPage endCursor }
      nodes { nameWithOwner isArchived
        object(expression: "HEAD:.github/workflows/pr-auto-review.yml") { ... on Blob { text } } } } } }' \
  --jq '.data.repositoryOwner.repositories.nodes[] | [.nameWithOwner, (.isArchived | not) and ((.object.text // "") | contains("chrischall/workflows/"))] | @tsv'); then
  echo "could not list $OWNER's repos" >&2; exit 2
fi
listed=$(jq -r --arg o "$OWNER/" '.repos[].repo | select(startswith($o))' "$HERE/fleet.json")

# A token that cannot see a repo leaves it out silently. Every registered repo
# must be in the answer, or the answer is not the whole list.
unseen=$(comm -23 <(printf '%s\n' "$listed" | sort) <(printf '%s\n' "$seen" | cut -f1 | sort))
if [ -n "$unseen" ]; then
  echo "the list for $OWNER is incomplete; it lacks: $(printf '%s' "$unseen" | tr '\n' ' ')" >&2; exit 2
fi

found=$(printf '%s\n' "$seen" | awk -F'\t' '$2 == "true" {print $1}' | sort | comm -23 - <(printf '%s\n' "$listed" "$SELF" | sort))
[ -z "$found" ] && exit 0
printf '%s\n' "$found"
exit 1
