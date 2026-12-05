#!/usr/bin/env bash
# asc-upload: upload an .ipa or .pkg to App Store Connect / TestFlight with
# the Mac's own Homebrew asc, authenticated ONLY by the env credentials
# apple-signing exported (ASC_* + ASC_BYPASS_KEYCHAIN + job-local config).
#
# Uses `asc publish testflight` throughout: with a group it attaches the build
# to that group, without one it passes --upload-only (the reason some repos
# hand-rolled `asc builds upload` was that `publish testflight` once required
# --group).
set -euo pipefail

# matches VALUE REGEX — the WHOLE value (a grep on a pipe would accept any one
# line of a multi-line value, and races SIGPIPE under pipefail).
matches() { [[ $1 =~ $2 ]]; }

ASC_BIN="${ASC_BIN:-/opt/homebrew/bin/asc}"
APP_ID="${APP_ID:-}"; IPA="${IPA:-}"; PKG="${PKG:-}"; GROUP="${GROUP:-}"
PLATFORM="${PLATFORM:-}"; VERSION="${VERSION:-}"; BUILD_NUMBER="${BUILD_NUMBER:-}"
WAIT="${WAIT:-true}"

die() { echo "::error::$*"; exit 1; }

matches "$APP_ID" '^[0-9]+$' || die "app-id must be the numeric App Store Connect app id (got '$APP_ID')."
if [ -n "$IPA" ] && [ -n "$PKG" ]; then die "Pass exactly one of ipa / pkg, not both."; fi
if [ -z "$IPA" ] && [ -z "$PKG" ]; then die "Pass one of ipa / pkg."; fi
ARTIFACT="${IPA:-$PKG}"
[ -f "$ARTIFACT" ] || die "$ARTIFACT does not exist."
if [ -n "$PKG" ]; then
  [ -n "$VERSION" ] && [ -n "$BUILD_NUMBER" ] && [ -n "$PLATFORM" ] \
    || die "A pkg upload needs version, build-number and platform (e.g. MAC_OS)."
fi
[ -z "$VERSION" ] || matches "$VERSION" '^[0-9]+\.[0-9]+\.[0-9]+$' || die "version must be X.Y.Z (got '$VERSION')."
[ -z "$BUILD_NUMBER" ] || matches "$BUILD_NUMBER" '^[0-9]+$' || die "build-number must be an integer (got '$BUILD_NUMBER')."
[ -z "$PLATFORM" ] || matches "$PLATFORM" '^[A-Z_]+$' || die "platform must be like IOS or MAC_OS (got '$PLATFORM')."
[ -z "$GROUP" ] || matches "$GROUP" '^[A-Za-z0-9,-]+$' || die "group must be 'internal' or comma-separated group ids (got '$GROUP')."

if [ -z "${ASC_KEY_ID:-}" ] || [ -z "${ASC_ISSUER_ID:-}" ] || [ -z "${ASC_PRIVATE_KEY_PATH:-}" ] \
   || [ "${ASC_BYPASS_KEYCHAIN:-}" != 1 ]; then
  die "No job-scoped ASC credentials in env. Run chrischall/workflows/.github/actions/apple-signing (asc-api-key: true) earlier in this job."
fi
[ -x "$ASC_BIN" ] || die "$ASC_BIN is missing. Install asc with Homebrew on the self-hosted Mac."

# Check the runner's asc has every flag used below, so a too-old asc fails
# here, not after (or halfway through) an upload.
require() { # require "<subcommand>" --flag...
  local cmd="$1" help; shift
  # shellcheck disable=SC2086 # the subcommand is deliberately word-split
  help=$("$ASC_BIN" $cmd --help 2>&1) || die "The runner's asc has no \`asc $cmd\`; update asc on the self-hosted Mac."
  for flag in "$@"; do
    grep -qE -- "^[[:space:]]+$flag( |,|=|$)" <<<"$help" \
      || die "The runner's \`asc $cmd\` has no $flag; update asc on the self-hosted Mac."
  done
}

ARGS=(--app "$APP_ID")
FLAGS=(--app --output)
if [ -n "$IPA" ]; then
  ARGS+=(--ipa "$IPA"); FLAGS+=(--ipa)
else
  ARGS+=(--pkg "$PKG" --version "$VERSION" --build-number "$BUILD_NUMBER" --platform "$PLATFORM")
  FLAGS+=(--pkg --version --build-number --platform)
fi
[ -n "$IPA" ] && [ -n "$VERSION" ] && { ARGS+=(--version "$VERSION"); FLAGS+=(--version); }
[ -n "$IPA" ] && [ -n "$BUILD_NUMBER" ] && { ARGS+=(--build-number "$BUILD_NUMBER"); FLAGS+=(--build-number); }
[ -n "$IPA" ] && [ -n "$PLATFORM" ] && { ARGS+=(--platform "$PLATFORM"); FLAGS+=(--platform); }
[ "$WAIT" = true ] && FLAGS+=(--wait)

if [ "$GROUP" = internal ]; then
  require "testflight groups list" --app --internal --output
fi
require "publish testflight" "${FLAGS[@]}" --group --upload-only

RESOLVED="$GROUP"
if [ "$GROUP" = internal ]; then
  # Every INTERNAL beta group (an external group never receives a build from
  # CI). Either envelope asc may print. BETA_GROUPS, not GROUPS: GROUPS is a
  # bash special variable and assignments to it do not stick.
  BETA_GROUPS=$("$ASC_BIN" testflight groups list --app "$APP_ID" --internal --output json \
    | jq -r '[((.data // .groups // [])[]? | .id)] | join(",")')
  RESOLVED="$BETA_GROUPS"
  if [ -z "$RESOLVED" ]; then
    echo "::warning::No internal TestFlight groups for app $APP_ID; uploading without attaching testers."
  else
    echo "Attaching to internal group(s): $RESOLVED"
  fi
fi
if [ -n "$RESOLVED" ]; then ARGS+=(--group "$RESOLVED"); else ARGS+=(--upload-only); fi
[ "$WAIT" = true ] && ARGS+=(--wait)
ARGS+=(--output json)

OUT_DIR="${RUNNER_TEMP:?RUNNER_TEMP is not set}/asc-upload"
mkdir -p "$OUT_DIR"
RESULT="$OUT_DIR/publish.json"
"$ASC_BIN" publish testflight "${ARGS[@]}" | tee "$RESULT"

BUILD_ID=$(jq -r '.publish.buildId // .buildId // empty' "$RESULT" 2>/dev/null || true)
STATE=$(jq -r '.publish.processingState // .processingState // empty' "$RESULT" 2>/dev/null || true)
{
  echo "build-id=$BUILD_ID"
  echo "processing-state=$STATE"
  echo "result-json=$RESULT"
} >> "$GITHUB_OUTPUT"
{
  echo "### App Store Connect upload"
  echo
  echo "**App:** $APP_ID — **Build ID:** \`${BUILD_ID:-unknown}\` — **State:** ${STATE:-unknown}"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
