#!/usr/bin/env bash
# Set a repo up to the fleet standard, and say whether it is.
#
# Usage: scripts/new-repo.sh <owner/repo>                     print the steps
#        scripts/new-repo.sh <owner/repo> --files <checkout>  write the generated files
#        scripts/new-repo.sh <owner/repo> --settings          labels, merge settings, ruleset
#        scripts/new-repo.sh <owner/repo> --npm               create the npm package and its trusted publisher
#        scripts/new-repo.sh <owner/repo> --check             report every gap, change nothing
#
# The pieces already existed (rollout.sh, ensure-labels.sh, update-ruleset.sh)
# but nothing ran them together or checked the result. duckdojo-mcp was built
# from the prose instead, and was missing its ruleset, auto-merge, squash
# settings and fleet.json entry; two PRs merged before their CI finished.
#
# A repo is set up when --check exits 0.
#   1 = a gap   2 = something could not be checked, which is not a pass
set -euo pipefail

USAGE='usage: new-repo.sh <owner/repo> [--files <checkout> | --settings | --npm | --check]'
REPO="${1:-}"; MODE="${2:-}"; DEST="${3:-}"
case "$REPO" in */*) ;; *) echo "$USAGE" >&2; exit 2 ;; esac
case "$MODE" in ""|--files|--settings|--npm|--check) ;; *) echo "$USAGE" >&2; exit 2 ;; esac

HERE="$(cd "$(dirname "$0")/.." && pwd)"
FLEET="$HERE/fleet.json"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT

if [ -z "$MODE" ]; then
  cat <<STEPS
Setting up $REPO, in this order:

  1. Create the GitHub repo and a local checkout.
  2. On a branch here, add its entry to fleet.json. Do not open the PR yet: it
     merges itself, and the sweep would report the missing files. A private
     repo needs "auto_merge_event": "pull_request_target"; a public one must
     not have it.
  3. scripts/new-repo.sh $REPO --files <checkout>
     Push the files to the default branch directly. This must come before 4:
     the ruleset blocks direct pushes, and it requires a status only ci.yml posts.
  4. scripts/new-repo.sh $REPO --settings
  5. By hand (the owner): the repo secrets and the Claude GitHub App.
  6. scripts/new-repo.sh $REPO --npm
     The owner runs this in a terminal and approves the 2FA prompts. It creates
     the npm package, so that 0.1.0 is published by GitHub Actions.
  7. Open the fleet.json PR and let the pipeline merge it.
  8. scripts/new-repo.sh $REPO --check
     Not set up until this prints OK.
  9. Build the MCP. npm drops a trusted publisher that has not published within
     2 days, so if --npm ran longer ago than that, run it again just before
     releasing 0.1.0.
STEPS
  exit 0
fi

cfg() { # cfg <key> -> value with defaults applied
  jq -r --arg repo "$REPO" --arg key "$1" \
    '(.repos[] | select(.repo == $repo)) as $r | ($r[$key] // .defaults[$key] // "")' "$FLEET"
}
if ! jq -e --arg r "$REPO" 'any(.repos[]; .repo == $r)' "$FLEET" >/dev/null; then
  echo "$REPO is not in this checkout's fleet.json. Add its entry first: every generated file comes from it." >&2
  exit 2
fi

# exists <api path> -> 0 yes, 1 no (404), 2 could not tell
exists() {
  gh api "$1" >/dev/null 2>"$WORK/err" && return 0
  grep -q 'HTTP 404' "$WORK/err" && return 1
  return 2
}

# GitHub blocks pull_request_target on public repos; on a private one the
# default event gives Dependabot runs no release token.
event_gap() {
  local private event
  private=$(gh api "repos/$REPO" --jq .private 2>"$WORK/err") || return 2
  event=$(cfg auto_merge_event)
  if [ "$private" = true ] && [ "$event" != pull_request_target ]; then
    echo "the repo is private, so its fleet.json entry needs \"auto_merge_event\": \"pull_request_target\""; return 1
  elif [ "$private" = false ] && [ "$event" = pull_request_target ]; then
    echo "the repo is public, so remove \"auto_merge_event\" from its fleet.json entry: GitHub blocks pull_request_target there"; return 1
  fi
}

# npm_name -> the npm package this repo publishes, or nothing; rc 2 if it cannot
# tell. A monorepo (no package_name) and a custom release are not this script's
# to set up. package.json decides the name: fleet.json's package_name is
# release-please's label, and musescore-mcp publishes @chrischall/musescore-mcp.
npm_name() {
  local label rc=0
  case "$(cfg release)" in mcp|library) label=$(cfg package_name) ;; *) return 0 ;; esac
  [ -n "$label" ] || return 0
  exists "repos/$REPO/contents/package.json" || rc=$?
  case "$rc" in
    1) echo "$label" ;;
    0) gh api "repos/$REPO/contents/package.json" -H 'Accept: application/vnd.github.raw' 2>"$WORK/err" |
         jq -er 'if .private == true then "" else .name // error("no name") end' 2>>"$WORK/err" || return 2 ;;
    *) return 2 ;;
  esac
}

# npm_state <name> -> absent | placeholder | created | proven; rc 2 if unreadable.
#   placeholder = only npm's own 0.0.0-stage, so nothing was approved yet
#   created     = a real version is live, but not one GitHub Actions published
#   proven      = the latest version came through the trusted publisher
npm_state() {
  if ! npm view "$1" --json --prefer-online >"$WORK/npm.json" 2>"$WORK/err"; then
    jq -e '.error.code == "E404"' "$WORK/npm.json" >/dev/null 2>&1 && { echo absent; return 0; }
    return 2
  fi
  jq -er '[.versions] | flatten | map(select(. != "0.0.0-stage")) as $real
    | if ($real | length) == 0 then "placeholder" else "live" end' "$WORK/npm.json" >"$WORK/state" || return 2
  if [ "$(cat "$WORK/state")" = placeholder ]; then echo placeholder
  elif jq -e '(._npmUser // "") | tostring | test("^GitHub Actions")' "$WORK/npm.json" >/dev/null; then echo proven
  else echo created; fi
}

# npm asks for 2FA only when its output is a terminal, so a command whose
# output is also needed has to run on one while `script` records it.
on_terminal() { # on_terminal <record file> <command...>
  local rec="$1"; shift
  if [ -n "${NEW_REPO_NO_TTY:-}" ]; then "$@" >"$rec"
  elif [ "$(uname)" = Darwin ]; then script -q "$rec" "$@"
  else script -qec "$(printf '%q ' "$@")" "$rec"; fi
}

if [ "$MODE" = --npm ]; then
  NAME=$(npm_name) || { echo "could not read $REPO's package.json: $(head -1 "$WORK/err")" >&2; exit 2; }
  [ -n "$NAME" ] || { echo "$REPO has no single npm package to set up (release type $(cfg release), package_name '$(cfg package_name)'). Set its packages up by hand." >&2; exit 2; }
  # NEW_REPO_NO_TTY is for the tests, whose npm never prompts.
  [ -n "${NEW_REPO_NO_TTY:-}" ] || { [ -t 0 ] && [ -t 1 ]; } || { echo "run --npm in a terminal: npm asks for 2FA there" >&2; exit 2; }
  v=$(npm --version)
  jq -ne --arg v "$v" '$v | split(".") | map(tonumber? // 0) >= [11,15,0]' >/dev/null ||
    { echo "npm $v cannot stage a package; 11.15.0 or later is needed (npm install -g npm@latest)" >&2; exit 2; }
  me=$(npm whoami 2>/dev/null) || { echo "not signed in to npm: run npm login, then this again" >&2; exit 2; }
  state=$(npm_state "$NAME") || { echo "could not read $NAME from the registry: $(head -1 "$WORK/err")" >&2; exit 2; }
  if [ "$state" != absent ] && ! jq -e --arg me "$me" \
    '[.maintainers] | flatten | map(if type == "object" then .name else split(" ")[0] end) | index($me) != null' "$WORK/npm.json" >/dev/null; then
    echo "$NAME belongs to another npm account, not $me. Pick another package_name." >&2; exit 1
  fi
  if [ "$state" = proven ]; then echo "$NAME already publishes from GitHub Actions. Nothing to do."; exit 0; fi

  again() { echo "$1 Run this again; it continues from here." >&2; exit 1; }
  fresh=""
  if [ "$state" != created ]; then
    fresh=1
    staged() { npm stage list "$NAME" --json 2>"$WORK/err" | jq -er 'map(select(.version == "0.0.0")) | last | .id // ""'; }
    id=$(staged) || { [ "$state" = absent ] && id=""; } || again "Could not list the staged versions of $NAME."
    if [ -z "$id" ]; then
      # Not the checkout: 0.0.0 only has to exist, and unfinished code that is
      # published cannot be taken back.
      mkdir "$WORK/pkg"
      jq -n --arg n "$NAME" --arg r "$REPO" '{name: $n, version: "0.0.0",
        description: "Reserves the name. The first release is 0.1.0.",
        repository: {type: "git", url: "git+https://github.com/\($r).git"}}' > "$WORK/pkg/package.json"
      printf '# %s\n\nThis version reserves the name. The first release is 0.1.0.\n' "$NAME" > "$WORK/pkg/README.md"
      echo "Staging $NAME 0.0.0. npm adds a 0.0.0-stage placeholder of its own."
      (cd "$WORK/pkg" && npm stage publish --access public) || again "Could not stage $NAME."
      id=$(staged) && [ -n "$id" ] || again "$NAME is staged, but npm does not list it yet."
    fi
    echo "Approving $NAME 0.0.0."
    npm stage approve "$id" || again "$NAME 0.0.0 is staged but not approved."
  fi

  # An unused publisher expires after 2 days and cannot be edited, only
  # replaced. Only this repo's are touched.
  if [ -z "$fresh" ]; then
    echo "Replacing any earlier trusted publisher for $REPO."
    on_terminal "$WORK/trust" npm trust list "$NAME" || again "Could not list the trusted publishers."
    sed $'s/\x1b\\[[0-9;]*[A-Za-z]//g' "$WORK/trust" | tr -d '\r' | awk -v repo="$REPO" '
      match($0, /(^|[^a-z])id: /)         { id = substr($0, RSTART + RLENGTH); next }
      match($0, /(^|[^a-z])repository: /) { if (substr($0, RSTART + RLENGTH) == repo && id != "") print id; id = "" }' > "$WORK/old"
    while IFS= read -r id <&3; do
      npm trust revoke "$NAME" "--id=$id" || again "Could not remove the earlier trusted publisher."
    done 3< "$WORK/old"
  fi
  set -- --repo "$REPO" --file release-please.yml --allow-publish --yes
  env=$(cfg publish_environment); [ -z "$env" ] || set -- "$@" --env "$env"
  echo "Trusting $REPO to publish $NAME."
  npm trust github "$NAME" "$@" || again "$NAME exists, but has no trusted publisher yet."
  npm access set mfa=publish "$NAME" || again "The trusted publisher is set, but tokens can still publish $NAME."
  echo "Done. GitHub Actions can publish $NAME 0.1.0."
  echo "npm drops the trusted publisher if nothing is published through it within 2 days. Later than that, run this again before the release."
  exit 0
fi

if [ "$MODE" = --files ]; then
  [ -n "$DEST" ] && [ -d "$DEST" ] || { echo "no checkout at '${DEST}'. $USAGE" >&2; exit 2; }
  rc=0; why=$(event_gap) || rc=$?
  [ "$rc" = 1 ] && { echo "$why" >&2; exit 1; }
  [ "$rc" = 0 ] || { echo "could not read $REPO: $(head -1 "$WORK/err")" >&2; exit 2; }
  bash "$HERE/scripts/rollout.sh" "$REPO" --render "$WORK/want" >/dev/null
  (cd "$WORK/want" && find . -type f | sed 's|^\./||' | sort) > "$WORK/names"
  clash=""
  while IFS= read -r f; do
    if [ -e "$DEST/$f" ] && ! cmp -s "$WORK/want/$f" "$DEST/$f"; then clash="$clash"$'\n'"  $f"; fi
  done < "$WORK/names"
  if [ -n "$clash" ]; then
    echo "These files differ from what fleet.json generates. Nothing was written; record the difference in fleet.json or remove the file:$clash" >&2
    exit 1
  fi
  cp -R "$WORK/want"/. "$DEST"/
  echo "Wrote to $DEST:"; sed 's/^/  /' "$WORK/names"
  exit 0
fi

if [ "$MODE" = --settings ]; then
  # Without ci.yml on the default branch nothing posts `ci-gated`, so
  # update-ruleset.sh would fall back to the legacy context and block every PR.
  if [ "$(cfg ci)" != none ]; then
    rc=0; exists "repos/$REPO/contents/.github/workflows/ci.yml" || rc=$?
    [ "$rc" = 1 ] && { echo "$REPO has no ci.yml on its default branch. Write the files with --files and push them first; nothing was changed." >&2; exit 2; }
    [ "$rc" = 0 ] || { echo "could not read $REPO's ci.yml: $(head -1 "$WORK/err"). Nothing was changed." >&2; exit 2; }
  fi
  bash "$HERE/scripts/ensure-labels.sh" "$REPO"
  bash "$HERE/scripts/update-ruleset.sh" "$REPO" --execute
  exit 0
fi

# --check
GAPS=0; UNKNOWN=0
gap()     { GAPS=$((GAPS+1)); printf 'GAP      %s\n' "$1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/           /'; }
unknown() { UNKNOWN=$((UNKNOWN+1)); printf 'UNKNOWN  %s\n' "$1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/           /'; }
verdict() { # verdict <rc> <gap text> <unknown text> <detail>
  case "$1" in 0) ;; 1) gap "$2" "$4" ;; *) unknown "$3" "$4" ;; esac
}

rc=0; out=$(event_gap) || rc=$?
verdict "$rc" "auto-merge event" "could not read the repo" "${out:-$(head -1 "$WORK/err" 2>/dev/null)}"

rc=0; out=$(bash "$HERE/scripts/rollout.sh" "$REPO" --check 2>&1) || rc=$?
verdict "$rc" "generated files differ from fleet.json" "could not compare the generated files" "$out"

rc=0; out=$(bash "$HERE/scripts/ensure-labels.sh" "$REPO" --check 2>&1) || rc=$?
verdict "$rc" "labels (fix: --settings)" "could not read the labels" "$out"

# --audit exits 1 for a gap and for a failed read alike; its text tells them apart.
rc=0; out=$(bash "$HERE/scripts/update-ruleset.sh" "$REPO" --audit 2>&1) || rc=$?
case "$rc:$out" in 0:*) ;; *': ERROR '*) rc=2 ;; esac
verdict "$rc" "merge settings or ruleset (fix: --settings)" "could not read the merge settings" "$out"

# fleet-conventions.md, "Bundling and the .mcpb": the allowlist replaces it.
rc=0; exists "repos/$REPO/contents/.mcpbignore" || rc=$?
case "$rc" in
  0) gap ".mcpbignore is present: delete it, so the release packs only what the manifest needs" ;;
  1) ;;
  *) unknown "could not look for .mcpbignore" "$(head -1 "$WORK/err")" ;;
esac

# Names only; GitHub never returns a secret's value. A personal account has no
# organization secrets, and asking for them there is a 422.
org_secrets() {
  local kind
  kind=$(gh api "repos/$REPO" --jq .owner.type) || return 1
  [ "$kind" = Organization ] || return 0
  gh api "repos/$REPO/actions/organization-secrets?per_page=100" --jq '.secrets[].name'
}
if have=$(gh api "repos/$REPO/actions/secrets?per_page=100" --jq '.secrets[].name' 2>"$WORK/err") &&
   org=$(org_secrets 2>"$WORK/err"); then
  for s in "$(cfg pat_secret)" CLAUDE_CODE_OAUTH_TOKEN; do
    printf '%s\n%s\n' "$have" "$org" | grep -xF -- "$s" >/dev/null || gap "secret $s is not set (the owner sets it)"
  done
else
  unknown "could not list the secrets" "$(head -1 "$WORK/err")"
fi

# The daily sweep reads main's fleet.json, not this checkout's.
if gh api repos/chrischall/workflows/contents/fleet.json -H 'Accept: application/vnd.github.raw' > "$WORK/main.json" 2>"$WORK/err" &&
   listed=$(jq -r --arg r "$REPO" 'any(.repos[]; .repo == $r)' "$WORK/main.json" 2>"$WORK/err"); then
  [ "$listed" = true ] || gap "the fleet.json entry is not merged to workflows main, so no sweep covers this repo"
else
  unknown "could not read workflows main's fleet.json" "$(head -1 "$WORK/err")"
fi

# A package only reads as proven once GitHub Actions published it; npm shows a
# trusted publisher's settings to nobody without 2FA.
unseen=""
if ! NAME=$(npm_name); then
  unknown "could not read package.json for the npm name" "$(head -1 "$WORK/err")"
elif [ -n "$NAME" ]; then
  if state=$(npm_state "$NAME"); then
    case "$state" in
      absent|placeholder) gap "npm package $NAME is not set up (the owner runs --npm)" ;;
      created) unseen=", the npm trusted publisher"
        echo "NOTE     $NAME has no release from GitHub Actions yet. Its trusted publisher expires 2 days after --npm, so run --npm again before the release if it is older." ;;
    esac
  else
    unknown "could not read npm package $NAME" "$(head -1 "$WORK/err")"
  fi
fi

echo "Not checked here: the Claude GitHub App (no App, no review comments)$unseen, and whether the secrets' values work."
if [ "$UNKNOWN" -gt 0 ]; then echo "INCOMPLETE $REPO: $UNKNOWN not checked, $GAPS gap(s)"; exit 2; fi
if [ "$GAPS" -gt 0 ]; then echo "NOT SET UP $REPO: $GAPS gap(s)"; exit 1; fi
echo "OK       $REPO"
