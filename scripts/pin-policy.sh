#!/usr/bin/env bash
# The fleet's action-pin policy, as one classifier both checks share:
#
#   - third-party actions ride an EXACT release tag: @v5.0.0 / @5.0.0
#     (superfly/flyctl-actions tags MAJOR.MINOR only, so @1.6 is its exact form)
#   - chrischall/workflows rides @main (every consumer deploys from main;
#     CLAUDE.md "Every consumer pins @main")
#   - nothing is ever pinned to a commit SHA — first-party included
#
# Sourced by scripts/action-pins.test.sh (this repo's own CI guard) and run by
# the daily fleet-drift sweep against every fleet repo, so the two can never
# disagree about what the policy is.
#
# Usage:
#   scripts/pin-policy.sh --dir <checkout>     scan a local checkout
#   scripts/pin-policy.sh --repo <owner/repo>  scan the default branch via gh
# Scans .github/workflows/*.y{a,}ml and .github/actions/**/*.y{a,}ml.
# Prints "<path>:<line>: <ref> (<reason>)" per violation, reason one of
# sha | major | branch | workflows-not-main.
# Exit: 0 clean, 1 violations, 2 could not check (never reported as clean).

# pin_violation <uses-ref>: prints the reason the ref breaks policy, or nothing.
pin_violation() {
  local ref="$1" owner version exact
  case "$ref" in ./*|docker://*|'${{'*) return 0 ;; esac
  case "$ref" in *@*) ;; *) return 0 ;; esac
  owner="${ref%%/*}"; version="${ref##*@}"
  if grep -Eq '^[0-9a-fA-F]{40}$' <<<"$version"; then echo sha; return 0; fi
  case "$ref" in
    chrischall/workflows/*|chrischall/workflows@*)
      [ "$version" = main ] || echo workflows-not-main
      return 0 ;;
  esac
  [ "$owner" = chrischall ] && return 0
  exact='^v?[0-9]+\.[0-9]+\.[0-9]+$'
  case "$ref" in superfly/flyctl-actions*@*) exact='^v?[0-9]+\.[0-9]+$' ;; esac
  grep -Eq "$exact" <<<"$version" && return 0
  if grep -Eq '^v?[0-9]+(\.[0-9]+)*$' <<<"$version"; then echo major; else echo branch; fi
}

# pin_ref_of <line>: the `uses:` value of a step/job line, or nothing. Comments
# and prose that merely mention `uses:` are not steps.
pin_ref_of() {
  printf '%s\n' "$1" | sed -nE 's/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?([^[:space:]"'\''#]+)["'\'']?.*/\2/p'
}

# pin_scan <label>: reads YAML on stdin, prints one line per violation.
pin_scan() {
  local label="$1" n=0 line ref why
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1))
    ref="$(pin_ref_of "$line")"
    [ -n "$ref" ] || continue
    why="$(pin_violation "$ref")"
    if [ -n "$why" ]; then printf '%s:%d: %s (%s)\n' "$label" "$n" "$ref" "$why"; fi
  done
}

pin_is_scanned_path() {
  case "$1" in
    .github/workflows/*/*) return 1 ;;
    .github/workflows/*.yml|.github/workflows/*.yaml) return 0 ;;
    .github/actions/*.yml|.github/actions/*.yaml) return 0 ;;
  esac
  return 1
}

pin_main() {
  local mode="${1:-}" target="${2:-}" out="" f
  case "$mode" in
    --dir)
      [ -d "$target" ] || { echo "pin-policy: no such directory: $target" >&2; return 2; }
      while IFS= read -r f; do
        pin_is_scanned_path "$f" || continue
        out+="$(pin_scan "$f" < "$target/$f")"$'\n'
      done < <(cd "$target" && find .github -type f 2>/dev/null | LC_ALL=C sort)
      ;;
    --repo)
      [ -n "$target" ] || { echo "pin-policy: --repo needs owner/repo" >&2; return 2; }
      local branch paths body
      branch="$(gh api "repos/$target" --jq .default_branch)" || { echo "pin-policy: cannot read $target" >&2; return 2; }
      paths="$(gh api "repos/$target/git/trees/$branch?recursive=1" \
                 --jq '.tree[] | select(.type == "blob") | .path')" \
        || { echo "pin-policy: cannot list $target@$branch" >&2; return 2; }
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        pin_is_scanned_path "$f" || continue
        body="$(gh api "repos/$target/contents/$f?ref=$branch" -H 'Accept: application/vnd.github.raw')" \
          || { echo "pin-policy: cannot read $target:$f" >&2; return 2; }
        out+="$(pin_scan "$f" <<<"$body")"$'\n'
      done <<<"$paths"
      ;;
    *) echo "usage: pin-policy.sh --dir <checkout> | --repo <owner/repo>" >&2; return 2 ;;
  esac
  out="$(printf '%s' "$out" | grep . || true)"
  [ -z "$out" ] && return 0
  printf '%s\n' "$out"
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  pin_main "$@"
  exit $?
fi
