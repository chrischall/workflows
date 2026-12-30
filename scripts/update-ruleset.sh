#!/usr/bin/env bash
# Converge a repo's merge protection on the fleet standard, or audit it.
#
# The standard, as every live fleet ruleset has it (mcp-fleet-builder
# SKILL.md, "Branch protection"): an ACTIVE ruleset on the default branch that
# blocks deletion and force-push, requires a pull request, and requires the
# `ci-gated` commit status; plus repo settings of allow auto-merge, squash-only
# merges, delete branch on merge, and (public repos) private vulnerability
# reporting. Each piece fails silently when missing.
# insync-mcp#8 found a repo whose PRs had merged with CI red for its whole
# history: the create path here wrote only `deletion` + the status check,
# nothing required a pull request, and with no required check pending the
# pipeline's merge fallback squashed each PR before its armed CI run finished.
#
# Modes (dry-run unless --execute; --audit never writes):
#   scripts/update-ruleset.sh <owner/repo> [<context>] [--execute]
#       Enable auto-merge, the squash-only policy and, on a public repo,
#       private vulnerability reporting; require the gate
#       context (given, else derived from the repo's CI stub: `ci-gated` in
#       status mode, legacy `ci / ci` otherwise) keeping every other required
#       check; narrow a pull-request rule that allows more than squash;
#       append any rule type the standard needs that no active
#       default-branch ruleset carries; or create the full ruleset when the
#       repo has none with a status check.
#   scripts/update-ruleset.sh <owner/repo> [<context>] --audit
#   scripts/update-ruleset.sh --audit --all [<context>]
#       Report each gap, one line per gap; exit 1 when any repo has one.
#       --all walks every repo in fleet.json and is audit-only. It then
#       checks delete-branch-on-merge and private vulnerability reporting on
#       every other non-archived, non-fork repo those owners have.
#
# Flip ruleset and stub together — requiring `ci-gated` while the stub still
# runs fail-mode blocks every merge (nothing ever posts the status), and a
# status-mode stub with a `ci / ci` ruleset leaves un-armed PRs mergeable by
# hand (the job is green). Protection split across several rulesets (one for
# deletion/force-push, one for PR + checks) is the live fleet shape and counts
# as converged; only what is missing from the UNION is added, to the ruleset
# that carries the status check.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
FLEET="$HERE/fleet.json"
USAGE='usage: update-ruleset.sh <owner/repo> [<context>] [--execute|--audit]  |  update-ruleset.sh --audit --all [<context>]'

EXECUTE="" AUDIT="" ALL="" POS=()
for arg in "$@"; do
  case "$arg" in
    --execute) EXECUTE=1 ;;
    --audit)   AUDIT=1 ;;
    --all)     ALL=1 ;;
    --*) echo "$USAGE" >&2; exit 2 ;;
    *) POS+=("$arg") ;;
  esac
done
if [ -n "$ALL" ]; then
  [ -n "$AUDIT" ] && [ -z "$EXECUTE" ] || { echo "--all is audit-only. $USAGE" >&2; exit 2; }
  REPOS=$(jq -r '.repos[].repo' "$FLEET")
  CONTEXT_ARG="${POS[0]:-}"
else
  REPOS="${POS[0]:?$USAGE}"
  CONTEXT_ARG="${POS[1]:-}"
fi

# The gate context a repo must require, when none is given on the command
# line: `ci-gated` for a stub in status mode (`gate-mode: status` for the
# reusable workflow, `mode: status` for the arm-gate composite), `ci / ci`
# for a legacy fail-mode stub or a repo with no ci.yml. Deriving it from the
# stub is what keeps a bare `--execute` from requiring a status that nothing
# posts, which blocks every PR (workflows#364). An explicit context still
# overrides, for the deliberate stub-and-ruleset flip.
#
# Only a 404 means "no stub". Any other failure to read ci.yml (rate limit,
# 5xx, auth) is an error, not `ci / ci`: treating it as the legacy context
# would let --execute migrate a ci-gated repo backwards on a bad day
# (workflows#366). Callers run this BEFORE any write.
GH_ERR="$(mktemp)"; trap 'rm -f "$GH_ERR"' EXIT
gate_context() {  # <owner/repo> -> context; fails on an unreadable stub
  if [ -n "$CONTEXT_ARG" ]; then printf '%s' "$CONTEXT_ARG"; return; fi
  local stub
  if stub=$(gh api -H 'Accept: application/vnd.github.raw' "repos/$1/contents/.github/workflows/ci.yml" 2>"$GH_ERR"); then
    if grep -qE '^[[:space:]]*(gate-mode|mode):[[:space:]]*["'"'"']?status' <<<"$stub"; then
      printf 'ci-gated'
    else
      printf 'ci / ci'
    fi
  elif grep -qE 'HTTP 404|Not Found' "$GH_ERR"; then
    printf 'ci / ci'
  else
    echo "$1: could not read .github/workflows/ci.yml, so the gate context is unknown: $(tr '\n' ' ' <"$GH_ERR")" >&2
    return 1
  fi
}

# Repo settings the pipeline depends on. Auto-merge must be ALLOWED or it
# stalls at the last step: arm-gate posts ci-gated, the review adds
# ready-to-merge, and then `gh pr merge --auto` fails with
#   GraphQL: Auto merge is not allowed for this repository (enablePullRequestAutoMerge)
# and the PR just sits there looking mergeable. `gh repo create` leaves it OFF
# and every merge method ON; the fleet squash-merges only (the PR title is the
# release decision) and deletes the branch on merge.
#
# The squash commit is the PR title alone (#400): the title is the release
# decision. GitHub's default, COMMIT_OR_PR_TITLE, squashes a single-commit PR
# under its COMMIT subject, so the decision moved from the title to the commit
# without anyone seeing: nullnet-app/encore-ios#39 was titled `fix(android): …`,
# its one commit said `refactor(android)!: …`, and it shipped 0.5.0 -> 1.0.0.
# The body is BLANK (owner decision 2026-12-11) rather than PR_BODY: release-
# please reads the body too, so a `BREAKING CHANGE:` line or a `feat: …` bullet
# in a PR description would bump a release the title never asked for. (GitHub
# allows COMMIT_OR_PR_TITLE only with COMMIT_MESSAGES, so both are set together.)
SETTINGS_WANT='{"allow_auto_merge":true,"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false,"delete_branch_on_merge":true,"squash_merge_commit_title":"PR_TITLE","squash_merge_commit_message":"BLANK"}'
SETTINGS_GAPS='def settings_gaps($s; $want):
  (if $s.allow_auto_merge != $want.allow_auto_merge then "auto-merge disabled: the pipeline arms PRs that never merge" else empty end),
  (if $s.allow_squash_merge != $want.allow_squash_merge then "squash merge disabled" else empty end),
  (if $s.allow_merge_commit != $want.allow_merge_commit then "merge commits allowed (fleet is squash-only)" else empty end),
  (if $s.allow_rebase_merge != $want.allow_rebase_merge then "rebase merges allowed (fleet is squash-only)" else empty end),
  (if $s.delete_branch_on_merge != $want.delete_branch_on_merge then "merged branches are not deleted" else empty end),
  (if $s.squash_merge_commit_title != $want.squash_merge_commit_title then "squash title is \($s.squash_merge_commit_title // "unreadable"), not PR_TITLE: a single-commit PR squashes under its commit subject, which then decides the release" else empty end),
  (if $s.squash_merge_commit_message != $want.squash_merge_commit_message then "squash body is \($s.squash_merge_commit_message // "unreadable"), not BLANK: release-please reads the body, so a line in it can bump the release" else empty end);'

# The rules every repo needs beside the status check. Zero approvals: the
# auto-review pipeline is the reviewer, and a human approval requirement
# would hold every armed PR. Squash is the only merge method the policy
# above leaves on, so the rule says the same.
PR_RULE='{"type":"pull_request","parameters":{"required_approving_review_count":0,"dismiss_stale_reviews_on_push":false,"require_code_owner_review":false,"require_last_push_approval":false,"required_review_thread_resolution":false,"allowed_merge_methods":["squash"]}}'
# A pull-request rule that allows any other method is a gap even though the
# repo settings refuse it too: the rule is what still holds if a setting is
# flipped (nullnet-app/allotmint, #380). One that names no methods is left alone.
LOOSE='def loose: .type == "pull_request" and ((.parameters.allowed_merge_methods // ["squash"]) != ["squash"]);'
STANDARD_RULES="[{\"type\":\"deletion\"},{\"type\":\"non_fast_forward\"},$PR_RULE]"

# Only the GATE context is swapped. The two gate modes require `ci / ci` or
# `ci-gated`; every other required check (CodeQL, a platform build, ...) and
# its integration_id binding must survive the flip. Rewriting the list to the
# single new context silently dropped them (fleet-audit#280). An entry that
# already names the new context is kept as-is, binding included.
GATE_CONTEXTS='["ci / ci","ci-gated"]'
MIGRATE='def migrate($ctx; $gates):
  if any(.[]; .context == $ctx)
  then map(select(.context == $ctx or (.context | IN($gates[]) | not)))
  else map(select(.context | IN($gates[]) | not)) + [{context: $ctx}] end;'

# Every ACTIVE branch ruleset that applies to the default branch, rules
# included (the list endpoint omits them). A ruleset covers it when its
# include list names `~DEFAULT_BRANCH`, `~ALL`, or the default branch by ref
# (`refs/heads/<name>`, whatever the repo's default is called). Tag rulesets,
# disabled drafts and rulesets scoped to other branches protect nothing here
# and do not count.
default_branch_rulesets() {  # <owner/repo> <default-branch> -> JSON array
  local out='[]' id
  for id in $(gh api "repos/$1/rulesets" --jq '.[] | select(.target=="branch") | .id'); do
    out=$(gh api "repos/$1/rulesets/$id" | jq -c --argjson acc "$out" --arg ref "refs/heads/$2" '
      if .enforcement == "active"
         and ((.conditions.ref_name.include // []) | any(. == "~DEFAULT_BRANCH" or . == "~ALL" or . == $ref))
      then $acc + [.] else $acc end')
  done
  printf '%s' "$out"
}

# The repo's effective `ci` from fleet.json (`defaults` merged with its
# entry). A `ci: none` repo (nullnet-app/nullnet) has no CI stub, so nothing
# ever posts `ci-gated`; requiring the status there would block every PR, so
# the standard waives that one rule for it. A repo not in fleet.json, or no
# fleet.json beside this script, is held to the full standard.
ci_mode() {  # <owner/repo> -> standard | custom | none
  [ -f "$FLEET" ] || { echo standard; return; }
  jq -r --arg repo "$1" '
    ([.repos[] | select(.repo == $repo)][0]) as $r
    | if $r == null then "standard" else ($r.ci // .defaults.ci // "standard") end' "$FLEET"
}

# The repo's `ruleset_audit` from fleet.json: empty (or `standard`) holds it
# to the full fleet standard; `branch-cleanup` holds it only to what any repo
# of these owners is held to — delete the branch on merge, and private
# vulnerability reporting when public — exactly as if it were not in fleet.json. That is nullnet-app/mcp-host-app: listed so its
# stubs are under the drift sweep, audited as it was before it was listed.
ruleset_audit() {  # <owner/repo> -> value, "" when unset
  [ -f "$FLEET" ] || return 0
  jq -r --arg repo "$1" '
    ([.repos[] | select(.repo == $repo)][0]) as $r
    | if $r == null then "" else ($r.ruleset_audit // .defaults.ruleset_audit // "") end' "$FLEET"
}

# Private vulnerability reporting, on every public repo. With it off, a public
# issue is the only channel a reporter has: 23 security reports were filed that
# way across four fleet repos on 2026-12-29. `gh repo create` leaves it OFF. It
# has its own endpoint (the `repos/<repo>` payload does not carry it), exists
# only on public repos, and cannot be changed on an archived one, so neither of
# those is asked. A failed read is an error, never "off".
PVR_GAP='private vulnerability reporting is off: a security report can only be filed as a public issue'
pvr_state() {  # <owner/repo> <settings JSON> -> on | off | n/a; fails when unreadable
  local enabled
  jq -e '.private == false and .archived != true' >/dev/null <<<"$2" || { echo n/a; return 0; }
  enabled=$(gh api "repos/$1/private-vulnerability-reporting" --jq .enabled) || return 1
  case "$enabled" in
    true) echo on ;;
    false) echo off ;;
    *) echo "$1: unexpected private-vulnerability-reporting answer '$enabled'" >&2; return 1 ;;
  esac
}

# The branch-cleanup audit: one header line, then its gaps if any.
# Returns 1 on a gap or a read error.
branch_cleanup_audit() {  # <owner/repo> <why>
  local settings found pvr
  if ! settings=$(gh api "repos/$1") || ! pvr=$(pvr_state "$1" "$settings"); then
    echo "$1: ERROR reading settings"; return 1
  fi
  found=$(jq -r 'if .delete_branch_on_merge == true then empty else "merged branches are not deleted" end' <<<"$settings")
  [ "$pvr" != off ] || found="${found:+$found$'\n'}$PVR_GAP"
  if [ -z "$found" ]; then
    echo "$1: ok ($2)"
  else
    echo "$1 ($2)"; printf '%s\n' "$found" | sed 's/^/  - /'; return 1
  fi
}

# One line per gap between a repo and the standard; nothing when converged.
gaps() {  # <owner/repo> <context> <ci-mode>
  local settings rulesets pvr
  settings=$(gh api "repos/$1")
  # Explicit: errexit is off inside the caller's `if ! found=$(gaps ...)`.
  pvr=$(pvr_state "$1" "$settings") || return 1
  [ "$pvr" != off ] || echo "$PVR_GAP"
  rulesets=$(default_branch_rulesets "$1" "$(jq -r '.default_branch // "main"' <<<"$settings")")
  jq -rn --argjson s "$settings" --argjson rs "$rulesets" --arg ctx "$2" --arg ci "$3" --arg q "'" --argjson want "$SETTINGS_WANT" "$SETTINGS_GAPS $LOOSE"'
    settings_gaps($s; $want),
    ($rs[] | .id as $id | .rules[] | select(loose)
      | "ruleset \($id) allows \(.parameters.allowed_merge_methods | join(", ")) (fleet is squash-only)"),
    ([$rs[].rules[].type] | unique) as $types
    | (if $types | index("deletion") != null then empty else "no active default-branch ruleset blocks deletion" end),
      (if $types | index("non_fast_forward") != null then empty else "no active default-branch ruleset blocks force-push" end),
      (if $types | index("pull_request") != null then empty else "no active default-branch ruleset requires a pull request" end),
      ([$rs[].rules[] | select(.type=="required_status_checks") | .parameters.required_status_checks[].context]) as $ctxs
      | if $ci == "none" or ($ctxs | index($ctx) != null) then empty
        else "no active default-branch ruleset requires the \($q)\($ctx)\($q) status"
             + (if ($ctxs | length) > 0 then " (requires: \($ctxs | join(", ")))" else "" end) end'
}

if [ -n "$AUDIT" ]; then
  rc=0
  for repo in $REPOS; do
    case "$(ruleset_audit "$repo")" in
      ""|standard) ;;
      branch-cleanup)
        branch_cleanup_audit "$repo" "ruleset_audit: branch-cleanup — branch cleanup and private reporting only" || rc=1
        continue ;;
      *) echo "$repo: ERROR ruleset_audit '$(ruleset_audit "$repo")' in fleet.json must be standard or branch-cleanup"; rc=1; continue ;;
    esac
    ci=$(ci_mode "$repo")
    if ! ctx=$(gate_context "$repo"); then
      echo "$repo: ERROR reading the CI stub (gate context unknown, not assumed)"; rc=1; continue
    fi
    if ! found=$(gaps "$repo" "$ctx" "$ci"); then
      echo "$repo: ERROR reading settings or rulesets"; rc=1; continue
    fi
    if [ -z "$found" ] && [ "$ci" = none ]; then
      echo "$repo: ok (ci: none, no status check expected)"
    elif [ -z "$found" ]; then
      echo "$repo: ok"
    else
      rc=1; echo "$repo"; printf '%s\n' "$found" | sed 's/^/  - /'
    fi
  done
  # --all also sweeps every non-archived, non-fork repo of the owners that
  # fleet.json names, for the ones it omits. Workflows itself, four private
  # tools and (until it was listed with ruleset_audit: branch-cleanup)
  # mcp-host-app were never listed, so nothing noticed they kept
  # merged branches (~500 dead head branches) while every fleet.json repo read
  # ok. They need not run the auto-review pipeline (no CI stub, no ruleset,
  # merge commits allowed), so they are held only to what holds for any repo:
  # delete the branch on merge, and private vulnerability reporting when
  # public. Report-only, like the rest of --audit.
  if [ -n "$ALL" ]; then
    for owner in $(jq -r '[.repos[].repo | split("/")[0]] | unique[]' "$FLEET"); do
      if ! listed=$(gh repo list "$owner" --no-archived --source --limit 1000 --json nameWithOwner --jq '.[].nameWithOwner'); then
        echo "$owner: ERROR listing repos (repos missing from fleet.json not audited)"; rc=1; continue
      fi
      for repo in $listed; do
        printf '%s\n' "$REPOS" | grep -qxF "$repo" && continue
        branch_cleanup_audit "$repo" "not in fleet.json: branch cleanup and private reporting only" || rc=1
      done
    done
  fi
  exit $rc
fi

REPO="$REPOS"

# A branch-cleanup repo is never converged on the fleet standard: --execute
# would write the very ruleset its fleet.json entry says it is exempt from.
case "$(ruleset_audit "$REPO")" in
  ""|standard) ;;
  branch-cleanup)
    echo "$REPO is ruleset_audit: branch-cleanup in fleet.json — held to delete-branch-on-merge and private vulnerability reporting only, never converged here. Drop the key to hold it to the full standard." >&2
    exit 2 ;;
  *) echo "$REPO: ruleset_audit '$(ruleset_audit "$REPO")' in fleet.json must be standard or branch-cleanup" >&2; exit 2 ;;
esac

# Resolve the gate context first: an unreadable stub aborts here, before any
# write, rather than after the settings PATCH.
CONTEXT=$(gate_context "$REPO")
[ -n "$CONTEXT_ARG" ] || echo "$REPO gate context from the CI stub: '$CONTEXT' (pass a context to override)"

# --- repo settings ---------------------------------------------------------
SETTINGS=$(gh api "repos/$REPO")
PVR=$(pvr_state "$REPO" "$SETTINGS")   # before any write: unreadable aborts here
# The squash title goes along whenever the body changes: GitHub answers 422 to
# squash_merge_commit_message on its own.
MISSING=$(jq -rn --argjson s "$SETTINGS" --argjson want "$SETTINGS_WANT" \
  '($s.squash_merge_commit_message != $want.squash_merge_commit_message) as $body
   | $want | to_entries[]
   | select($s[.key] != .value or ($body and .key == "squash_merge_commit_title"))
   | "\(.key)=\(.value)"')
if [ -z "$MISSING" ]; then
  echo "$REPO merge settings already converged (auto-merge on, squash-only under the PR title alone, delete branch on merge)."
else
  echo "$REPO merge settings to set: $(echo "$MISSING" | tr '\n' ' ')"
  if [ -n "$EXECUTE" ]; then
    FIELDS=()
    for kv in $MISSING; do FIELDS+=(-F "$kv"); done
    gh api -X PATCH "repos/$REPO" "${FIELDS[@]}" >/dev/null
    echo "  set."
  fi
fi

if [ "$PVR" = off ]; then
  echo "$REPO private vulnerability reporting: off -> on"
  if [ -n "$EXECUTE" ]; then
    gh api -X PUT "repos/$REPO/private-vulnerability-reporting" >/dev/null
    echo "  set."
  else
    echo "  (dry run)"
  fi
fi

# --- ruleset -----------------------------------------------------------------
RULESETS=$(default_branch_rulesets "$REPO" "$(jq -r '.default_branch // "main"' <<<"$SETTINGS")")
# Narrow any pull-request rule that allows more than squash, in whichever
# ruleset holds it, and carry the result forward: a later PUT of the same
# ruleset is built from $RULESETS and must not widen it again.
NARROWED=""
for id in $(jq -r "$LOOSE"' .[] | select(any(.rules[]; loose)) | .id' <<<"$RULESETS"); do
  NARROWED=1
  echo "$REPO ruleset $id merge methods: $(jq -r --arg id "$id" "$LOOSE"' .[] | select((.id|tostring) == $id) | .rules[] | select(loose) | .parameters.allowed_merge_methods | join(", ")' <<<"$RULESETS") -> squash"
  RULESETS=$(jq -c --arg id "$id" "$LOOSE"' map(if (.id|tostring) == $id then .rules |= map(if loose then .parameters.allowed_merge_methods = ["squash"] else . end) else . end)' <<<"$RULESETS")
  if [ -n "$EXECUTE" ]; then
    jq -c --arg id "$id" '.[] | select((.id|tostring) == $id)
      | {name, target, enforcement, bypass_actors: (.bypass_actors // []), conditions, rules}' <<<"$RULESETS" \
    | gh api -X PUT "repos/$REPO/rulesets/$id" --input - >/dev/null
    echo "  narrowed."
  else
    echo "  (dry run)"
  fi
done
# The ruleset that carries the status check is the one edited; the standard
# rules missing from the UNION of active rulesets are appended to it.
RID=$(jq -r '[.[] | select(any(.rules[]; .type=="required_status_checks"))][0].id // empty' <<<"$RULESETS")
ADD_RULES=$(jq -c --argjson have "$(jq -c '[.[].rules[].type] | unique' <<<"$RULESETS")" \
  'map(select(.type as $t | ($have | index($t)) == null))' <<<"$STANDARD_RULES")
ADD_TYPES=$(jq -r 'map(.type) | join(", ") | if . == "" then "none" else . end' <<<"$ADD_RULES")

if [ "$(ci_mode "$REPO")" = none ]; then
  # No CI stub, so no status is ever posted: never require one here. Only the
  # standard rules are converged, into the first active default-branch
  # ruleset, or a new one when there is none.
  echo "$REPO is ci: none in fleet.json — no status check required; rules to add: $ADD_TYPES"
  [ "$ADD_TYPES" != none ] || exit 0
  [ -n "$EXECUTE" ] || { echo "(dry run)"; exit 0; }
  RID=$(jq -r '.[0].id // empty' <<<"$RULESETS")
  if [ -n "$RID" ]; then
    jq -c --argjson add "$ADD_RULES" '.[0] | .rules += $add | {name, target, enforcement, bypass_actors: (.bypass_actors // []), conditions, rules}' <<<"$RULESETS" \
    | gh api -X PUT "repos/$REPO/rulesets/$RID" --input - >/dev/null
    echo "Updated."
  else
    jq -n --argjson add "$ADD_RULES" '{name: "protect-default-branch", target: "branch", enforcement: "active",
      conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}}, rules: $add}' \
    | gh api -X POST "repos/$REPO/rulesets" --input - >/dev/null
    echo "Created."
  fi
  exit 0
fi

if [ -n "$RID" ]; then
  FULL=$(jq -c --arg id "$RID" '.[] | select((.id|tostring) == $id)' <<<"$RULESETS")
  CHECKS=$(jq -c '[.rules[] | select(.type=="required_status_checks") | .parameters.required_status_checks[]]' <<<"$FULL")
  AFTER=$(jq -c --arg ctx "$CONTEXT" --argjson gates "$GATE_CONTEXTS" "$MIGRATE migrate(\$ctx; \$gates)" <<<"$CHECKS")
  echo "$REPO ruleset $RID required checks:"
  echo "  before: $(jq -r 'map(.context) | join(", ") | if . == "" then "<none>" else . end' <<<"$CHECKS")"
  echo "  after:  $(jq -r 'map(.context) | join(", ")' <<<"$AFTER")"
  echo "  rules to add: $ADD_TYPES"
  # A PUT replaces the whole ruleset, so it only happens when something
  # differs, and it carries bypass_actors through — a projection without them
  # would strip every bypass on every run.
  if [ "$AFTER" = "$CHECKS" ] && [ "$ADD_TYPES" = none ]; then
    echo "  nothing ${NARROWED:+else }to change."; exit 0
  fi
  [ -n "$EXECUTE" ] || { echo "(dry run)"; exit 0; }
  jq --arg ctx "$CONTEXT" --argjson gates "$GATE_CONTEXTS" --argjson add "$ADD_RULES" "$MIGRATE"'
    .rules = [.rules[] | if .type=="required_status_checks"
      then .parameters.required_status_checks |= migrate($ctx; $gates) else . end] + $add
    | {name, target, enforcement, bypass_actors: (.bypass_actors // []), conditions, rules}' <<<"$FULL" \
  | gh api -X PUT "repos/$REPO/rulesets/$RID" --input - >/dev/null
  echo "Updated."
else
  echo "$REPO has no active default-branch ruleset with a status check — creating one requiring '$CONTEXT' plus: $ADD_TYPES."
  [ -n "$EXECUTE" ] || { echo "(dry run)"; exit 0; }
  jq -n --arg ctx "$CONTEXT" --argjson add "$ADD_RULES" '{
    name: "ci",
    target: "branch",
    enforcement: "active",
    conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}},
    rules: ($add + [
      {type: "required_status_checks",
       parameters: {strict_required_status_checks_policy: false,
                    required_status_checks: [{context: $ctx}]}}])
    }' | gh api -X POST "repos/$REPO/rulesets" --input - >/dev/null
  echo "Created."
fi
