#!/usr/bin/env bash
# apple-signing: put a job's Apple signing material on the shared self-hosted
# Mac in a form apple-signing-cleanup can remove completely.
#
# The Mac is NOT ephemeral and runs every Apple repo's jobs, so everything
# here is job-scoped and recorded:
#   - certificates go into a keychain under $RUNNER_TEMP with a random
#     password, PREPENDED to the user search list (existing entries kept); the
#     default and login keychains are never changed;
#   - the search list is recorded BEFORE anything changes, so cleanup has
#     something to restore whatever fails below;
#   - keys are imported with -T for named tools, never -A (fleet-audit#944:
#     -A opens the distribution key to every app in the owner's session);
#   - provisioning profiles are recorded only if THIS job created the file;
#   - the ASC .p8 and asc's config live under $RUNNER_TEMP; asc is told to
#     ignore any login stored on the Mac (ASC_BYPASS_KEYCHAIN + an empty
#     job-local ASC_CONFIG_PATH), so env credentials are its only source.
#
# Secrets are read from env vars NAMED by the inputs (composite actions have
# no `secrets` context); the caller maps them on the step's `env:`.
set -euo pipefail

# matches VALUE REGEX — the WHOLE value (a grep on a pipe would accept any one
# line of a multi-line value, and races SIGPIPE under pipefail).
matches() { [[ $1 =~ $2 ]]; }
umask 077

STATE="${RUNNER_TEMP:?RUNNER_TEMP is not set}/apple-signing"
KEYCHAIN_PATH="$STATE/signing.keychain-db"

if [ "${RUNNER_OS:-}" != "macOS" ]; then
  echo "::error::apple-signing runs on a macOS runner only (RUNNER_OS='${RUNNER_OS:-}')."
  exit 1
fi
if [ -e "$KEYCHAIN_PATH" ] || [ -e "$STATE/keychain-search-list.orig" ]; then
  echo "::error::apple-signing already ran in this job; call it once per job (a second keychain would be orphaned)."
  exit 1
fi
mkdir -p "$STATE"

# read_env NAME — the value of the env var NAME. NAME comes from an input, so
# it is validated as an identifier and read by indirection, never evaluated.
read_env() {
  local name="$1"
  if ! matches "$name" '^[A-Za-z_][A-Za-z0-9_]*$'; then
    echo "::error::'$name' is not a valid environment variable name." >&2
    return 1
  fi
  printf '%s' "${!name:-}"
}
require_env() {
  local name="$1" value
  value="$(read_env "$name")" || return 1
  if [ -z "$value" ]; then
    echo "::error::$name is empty or unset. Map the secret onto this step's env: ($name: \${{ secrets.$name }})." >&2
    return 1
  fi
  printf '%s' "$value"
}

# --- Xcode -------------------------------------------------------------------
if [ -n "${DEVELOPER_DIR_IN:-}" ]; then
  if [ ! -d "$DEVELOPER_DIR_IN" ]; then
    echo "::error::developer-dir '$DEVELOPER_DIR_IN' does not exist on this runner."
    exit 1
  fi
  echo "DEVELOPER_DIR=$DEVELOPER_DIR_IN" >> "$GITHUB_ENV"
  export DEVELOPER_DIR="$DEVELOPER_DIR_IN"
fi

# --- App Store Connect API key ---------------------------------------------
ASC_KEY_PATH=""
if [ "${ASC_API_KEY:-true}" = "true" ]; then
  KEY_ID="$(require_env "$ASC_KEY_ID_ENV")"
  ISSUER_ID="$(require_env "$ASC_ISSUER_ID_ENV")"
  KEY_B64="$(require_env "$ASC_PRIVATE_KEY_ENV")"
  if ! matches "$KEY_ID" '^[A-Za-z0-9]+$'; then
    echo "::error::$ASC_KEY_ID_ENV is not an App Store Connect key id."
    exit 1
  fi
  mkdir -p "$STATE/private_keys" "$STATE/asc"
  chmod 700 "$STATE/private_keys"
  ASC_KEY_PATH="$STATE/private_keys/AuthKey_${KEY_ID}.p8"
  printf '%s' "$KEY_B64" | base64 --decode > "$ASC_KEY_PATH"
  chmod 600 "$ASC_KEY_PATH"
  export ASC_KEY_ID="$KEY_ID" ASC_ISSUER_ID="$ISSUER_ID" ASC_PRIVATE_KEY_PATH="$ASC_KEY_PATH" \
         ASC_BYPASS_KEYCHAIN=1 ASC_CONFIG_PATH="$STATE/asc/config.json"
  {
    echo "ASC_KEY_ID=$ASC_KEY_ID"
    echo "ASC_ISSUER_ID=$ASC_ISSUER_ID"
    echo "ASC_PRIVATE_KEY_PATH=$ASC_PRIVATE_KEY_PATH"
    echo "ASC_BYPASS_KEYCHAIN=1"
    echo "ASC_CONFIG_PATH=$ASC_CONFIG_PATH"
  } >> "$GITHUB_ENV"
  echo "asc-private-key-path=$ASC_KEY_PATH" >> "$GITHUB_OUTPUT"
fi

# --- Keychain ------------------------------------------------------------------
# Validate every certificate's env vars before the keychain exists.
CERT_LINES=()
while IFS= read -r line; do
  line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [ -z "$line" ] && continue
  read -r p12_env pw_env extra <<<"$line"
  if [ -z "${pw_env:-}" ] || [ -n "${extra:-}" ]; then
    echo "::error::certificates: each line must be '<P12_B64_ENV> <PASSWORD_ENV>' (got '$line')."
    exit 1
  fi
  require_env "$p12_env" >/dev/null
  require_env "$pw_env" >/dev/null
  CERT_LINES+=("$p12_env $pw_env")
done <<<"${CERTIFICATES:-}"
if [ "${#CERT_LINES[@]}" -eq 0 ]; then
  echo "::error::certificates: no certificate to import."
  exit 1
fi

TRUST=()
for app in ${TRUSTED_APPS:-}; do TRUST+=(-T "$app"); done

# Record the search list FIRST, one path per line (a path with a space stays
# one entry). Cleanup restores from this if the live list is unreadable.
security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//' \
  > "$STATE/keychain-search-list.orig"

KEYCHAIN_PASSWORD="$(openssl rand -hex 32)"
echo "::add-mask::$KEYCHAIN_PASSWORD"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"

SEARCH=("$KEYCHAIN_PATH")
while IFS= read -r kc; do
  [ -n "$kc" ] && SEARCH+=("$kc")
done < "$STATE/keychain-search-list.orig"
security list-keychains -d user -s "${SEARCH[@]}"

i=0
for entry in "${CERT_LINES[@]}"; do
  read -r p12_env pw_env <<<"$entry"
  i=$((i + 1))
  P12="$STATE/cert$i.p12"
  read_env "$p12_env" | base64 --decode > "$P12"
  security import "$P12" -k "$KEYCHAIN_PATH" -P "$(read_env "$pw_env")" \
    ${TRUST[@]+"${TRUST[@]}"} -t cert -f pkcs12
  rm -f "$P12"
  echo "Imported the certificate from $p12_env"
done

# Without this, codesign prompts for the keychain password and hangs the job.
if ! security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null; then
  echo "::warning::set-key-partition-list failed; codesign may prompt for keychain access."
fi
echo "keychain-path=$KEYCHAIN_PATH" >> "$GITHUB_OUTPUT"

if [ -n "${TEAM_ID:-}" ]; then
  IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN_PATH")"
  if [[ $IDENTITIES != *"($TEAM_ID)"* ]]; then
    echo "::error::No valid signing identity for team $TEAM_ID in the imported certificates."
    printf '%s\n' "$IDENTITIES"
    exit 1
  fi
  echo "Signing identity for team $TEAM_ID present."
fi

# --- Provisioning profiles ---------------------------------------------------
if [ -n "${PROFILE_DIRS:-}" ]; then
  DIRS_RAW="$PROFILE_DIRS"
else
  # Xcode 16+ reads the first; older tools and xcodebuild -exportArchive the second.
  DIRS_RAW="$HOME/Library/MobileDevice/Provisioning Profiles
$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
fi
DIRS=()
while IFS= read -r d; do [ -n "$d" ] && DIRS+=("$d"); done <<<"$DIRS_RAW"

UUIDS=()
install_profile() { # install_profile FILE LABEL
  local file="$1" label="$2" uuid dir dest
  security cms -D -i "$file" > "$file.plist"
  uuid="$(python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["UUID"])' "$file.plist")"
  if ! matches "$uuid" '^[A-Za-z0-9-]+$'; then
    echo "::error::$label: unexpected profile UUID '$uuid'."
    return 1
  fi
  for dir in "${DIRS[@]}"; do
    mkdir -p "$dir"
    dest="$dir/$uuid.mobileprovision"
    if [ ! -e "$dest" ]; then
      cp "$file" "$dest"
      echo "$dest" >> "$STATE/installed-profiles.txt"
    fi
  done
  UUIDS+=("$uuid")
  echo "Installed $label (UUID $uuid)"
}

n=0
while IFS= read -r id; do
  id="$(printf '%s' "$id" | tr -d '[:space:]')"
  [ -z "$id" ] && continue
  if [ -z "$ASC_KEY_PATH" ]; then
    echo "::error::profile-ids needs the ASC API key (asc-api-key: true) to download profiles."
    exit 1
  fi
  if ! matches "$id" '^[A-Za-z0-9]+$'; then
    echo "::error::profile-ids: '$id' is not a profile id."
    exit 1
  fi
  if [ ! -x "$ASC_BIN" ]; then
    echo "::error::$ASC_BIN is missing. Install asc with Homebrew on the self-hosted Mac."
    exit 1
  fi
  n=$((n + 1))
  "$ASC_BIN" profiles download --id "$id" --output "$STATE/profile$n.mobileprovision"
  install_profile "$STATE/profile$n.mobileprovision" "profile $id"
done <<<"${PROFILE_IDS:-}"

for env_name in ${PROFILE_ENVS:-}; do
  value="$(require_env "$env_name")"
  n=$((n + 1))
  printf '%s' "$value" | base64 --decode > "$STATE/profile$n.mobileprovision"
  install_profile "$STATE/profile$n.mobileprovision" "profile from $env_name"
done

echo "profile-uuids=${UUIDS[*]+${UUIDS[*]}}" >> "$GITHUB_OUTPUT"
echo "Signing material ready. Run apple-signing-cleanup under if: always()."
