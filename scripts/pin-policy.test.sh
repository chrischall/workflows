#!/usr/bin/env bash
# Unit tests for scripts/pin-policy.sh — the fleet-wide action-pin audit the
# daily fleet-drift sweep runs against every repo in fleet.json.
#
# The policy (docs/fleet-conventions.md, action-pins.test.sh for this repo):
#   third-party actions ride an EXACT release tag (@v5.0.0), chrischall/workflows
#   rides @main, and nothing is ever pinned to a commit SHA.
# action-pins.test.sh enforced that here; nothing enforced it in the fleet, and
# 14 repos had 82 floating major pins (@v4) by 2026-12-05. This pins the
# classifier and both scan modes, with `gh` stubbed for the remote one.
#
# Usage: bash scripts/pin-policy.test.sh
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/scripts/pin-policy.sh"
# Not cleaned up on exit: fleet rule — no `rm -rf` on a variable path.
TMP="$(mktemp -d)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# shellcheck source=scripts/pin-policy.sh
. "$SCRIPT" || { echo "FAIL: cannot source $SCRIPT"; exit 1; }

# --- classifier ---------------------------------------------------------------
want() { # want <ref> <expected reason or "">
  local got; got="$(pin_violation "$1")"
  if [ "$got" = "$2" ]; then ok "pin_violation $1 -> ${2:-allowed}"
  else bad "pin_violation $1" "got '$got', wanted '${2:-}'"; fi
}
want actions/checkout@v7.0.1                                      ""
want googleapis/release-please-action@v5.0.0                      ""
want gradle/actions/setup-gradle@4.2.1                            ""
want superfly/flyctl-actions/setup-flyctl@1.6                     ""
want chrischall/workflows/.github/workflows/reusable-mcp-ci.yml@main ""
want chrischall/workflows/.github/actions/mcp-publish@main        ""
want chrischall/mcp-utils/.github/actions/install-mcp-publisher@main ""
want actions/checkout@v7                                          major
want gradle/actions/setup-gradle@v4                               major
want owner/repo@v4.4                                              major
want superfly/flyctl-actions/setup-flyctl@1                       major
want actions/checkout@main                                        branch
want superfly/flyctl-actions/setup-flyctl@master                  branch
want owner/repo@release-branch                                    branch
want googleapis/release-please-action@45996ed1f6d02564a971a2fa1b5860e934307cf7 sha
want chrischall/workflows/.github/workflows/x.yml@45996ed1f6d02564a971a2fa1b5860e934307cf7 sha
want chrischall/workflows/.github/workflows/x.yml@v1              workflows-not-main
want chrischall/workflows/.github/actions/mcp-publish@feat/x      workflows-not-main
want ./.github/actions/mcp-publish                                ""
want docker://alpine:3.20                                         ""

# --- line scanner ---------------------------------------------------------------
cat > "$TMP/wf.yml" <<'YAML'
name: x
jobs:
  a:
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-node@v6.0.0
      # - uses: actions/cache@v4   (a comment, not a step)
      - name: x
        uses: "gradle/actions/setup-gradle@v4"
      - run: echo "prose about uses: foo/bar@master is not a step"
  b:
    uses: chrischall/workflows/.github/workflows/reusable-mcp-ci.yml@main
  c:
    uses: 'owner/repo/sub@45996ed1f6d02564a971a2fa1b5860e934307cf7' # v1.2.3
YAML
got="$(pin_scan .github/workflows/wf.yml < "$TMP/wf.yml")"
wanted='.github/workflows/wf.yml:5: actions/checkout@v7 (major)
.github/workflows/wf.yml:9: gradle/actions/setup-gradle@v4 (major)
.github/workflows/wf.yml:14: owner/repo/sub@45996ed1f6d02564a971a2fa1b5860e934307cf7 (sha)'
[ "$got" = "$wanted" ] && ok "pin_scan reports path:line: ref (reason) for step/job uses only" \
  || bad "pin_scan output" "got:
$got"

# --- --dir mode -------------------------------------------------------------------
mkdir -p "$TMP/clean/.github/workflows" "$TMP/dirty/.github/workflows" "$TMP/dirty/.github/actions/thing"
printf 'jobs:\n  a:\n    steps:\n      - uses: actions/checkout@v7.0.1\n' > "$TMP/clean/.github/workflows/ci.yml"
cp "$TMP/wf.yml" "$TMP/dirty/.github/workflows/wf.yaml"
printf 'runs:\n  using: composite\n  steps:\n    - uses: actions/cache@v4\n' > "$TMP/dirty/.github/actions/thing/action.yml"
out="$(bash "$SCRIPT" --dir "$TMP/clean" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && ok "--dir: a clean repo exits 0 and prints nothing" \
  || bad "--dir clean" "rc=$rc $out"
out="$(bash "$SCRIPT" --dir "$TMP/dirty" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "--dir: violations exit 1" || bad "--dir: violations exit 1" "rc=$rc $out"
grep -q '^.github/actions/thing/action.yml:4: actions/cache@v4 (major)$' <<<"$out" \
  && ok "--dir: composite actions are scanned too" || bad "--dir: composite actions scanned" "$out"
grep -q '^.github/workflows/wf.yaml:5:' <<<"$out" \
  && ok "--dir: .yaml workflows are scanned" || bad "--dir: .yaml workflows scanned" "$out"
[ "$(grep -c . <<<"$out")" -eq 4 ] && ok "--dir: one line per violation" || bad "--dir: one line per violation" "$out"
out="$(bash "$SCRIPT" --dir "$TMP/nope" 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && ok "--dir: a missing dir is an error (exit 2), not clean" || bad "--dir missing" "rc=$rc $out"

# --- --repo mode (gh stubbed) -----------------------------------------------------------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Serves $GH_FIXTURE/<path> for contents calls and a tree listing of it.
echo "$*" >> "$GH_LOG"
[ "${GH_FAIL:-}" = 1 ] && { echo "gh: HTTP 500" >&2; exit 1; }
args="$*"
case "$args" in
  *"git/trees/"*)
    (cd "$GH_FIXTURE" && find . -type f | sed 's#^\./##' | LC_ALL=C sort) ;;
  *"/contents/"*)
    p="${args#*/contents/}"; p="${p%% *}"; p="${p%%\?*}"
    cat "$GH_FIXTURE/$p" ;;
  "api repos/"*)
    echo main ;;
  *) echo "unexpected gh: $args" >&2; exit 9 ;;
esac
STUB
chmod +x "$TMP/bin/gh"
mkdir -p "$TMP/remote/.github/workflows" "$TMP/remote/src"
cp "$TMP/dirty/.github/workflows/wf.yaml" "$TMP/remote/.github/workflows/"
printf 'uses: actions/cache@v4\n' > "$TMP/remote/src/not-a-workflow.yml"
run_repo() { PATH="$TMP/bin:$PATH" GH_FIXTURE="$TMP/remote" GH_LOG="$TMP/gh.log" bash "$SCRIPT" --repo FAKE/r 2>&1; }
: > "$TMP/gh.log"; out="$(run_repo)"; rc=$?
[ "$rc" -eq 1 ] && [ "$(grep -c . <<<"$out")" -eq 3 ] \
  && ok "--repo: reads the default branch's workflows over the API" || bad "--repo violations" "rc=$rc $out"
grep -q not-a-workflow <<<"$out" && bad "--repo: only .github/workflows and .github/actions are scanned" "$out" \
  || ok "--repo: only .github/workflows and .github/actions are scanned"
: > "$TMP/gh.log"; out="$(GH_FAIL=1 run_repo)"; rc=$?
[ "$rc" -eq 2 ] && ok "--repo: an API failure is exit 2 (unchecked), never clean" || bad "--repo api failure" "rc=$rc $out"

# --- this repo's own guard shares the classifier ------------------------------------------
grep -q 'pin-policy.sh' "$HERE/scripts/action-pins.test.sh" \
  && ok "action-pins.test.sh uses the same classifier" \
  || bad "action-pins.test.sh uses the same classifier" "it keeps its own copy, which can drift from the fleet audit"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
