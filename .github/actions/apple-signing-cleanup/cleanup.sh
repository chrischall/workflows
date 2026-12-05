#!/usr/bin/env bash
# apple-signing-cleanup: undo apple-signing on the shared self-hosted Mac.
#
# Must run under `if: always()` and LAST (after any failure-path artifact
# upload): composite actions have no post step, so nothing else removes the
# keychain, the .p8 or the profiles when a job fails mid-way. Never fails the
# job — the verdict was decided by the steps before it — and is a no-op when
# apple-signing never ran or this already ran.
set -uo pipefail

if [ -z "${RUNNER_TEMP:-}" ] || [ ! -d "$RUNNER_TEMP" ]; then
  echo "::warning::RUNNER_TEMP is unset; nothing to clean."
  exit 0
fi
STATE="$RUNNER_TEMP/apple-signing"
KEYCHAIN_PATH="$STATE/signing.keychain-db"
ORIG="$STATE/keychain-search-list.orig"

if [ ! -d "$STATE" ]; then
  echo "apple-signing did not run in this job (or was already cleaned); nothing to do."
  exit 0
fi

# 1. Search list: the CURRENT list minus this job's keychain. That equals the
#    recorded original unless something else changed it mid-job, and such a
#    change is its owner's to keep. Compared as written and symlink-resolved,
#    since `security` may print either spelling. Falls back to the recorded
#    original when the live list cannot be read.
KEYCHAIN_REAL="$(cd "$STATE" 2>/dev/null && pwd -P)/signing.keychain-db"
RESTORE=()
if CURRENT="$(security list-keychains -d user 2>/dev/null)"; then
  while IFS= read -r kc; do
    if [ -n "$kc" ] && [ "$kc" != "$KEYCHAIN_PATH" ] && [ "$kc" != "$KEYCHAIN_REAL" ]; then
      RESTORE+=("$kc")
    fi
  done < <(printf '%s\n' "$CURRENT" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')
fi
if [ "${#RESTORE[@]}" -eq 0 ] && [ -s "$ORIG" ]; then
  while IFS= read -r kc; do [ -n "$kc" ] && RESTORE+=("$kc"); done < "$ORIG"
fi
if [ "${#RESTORE[@]}" -gt 0 ]; then
  security list-keychains -d user -s "${RESTORE[@]}" \
    || echo "::warning::Could not restore the keychain search list."
fi
if [ -s "$ORIG" ] && [ "${#RESTORE[@]}" -gt 0 ] && ! diff -q <(printf '%s\n' "${RESTORE[@]}") "$ORIG" >/dev/null 2>&1; then
  echo "::warning::The keychain search list changed during this job for reasons other than this job's keychain; kept the current entries."
fi

# 2. The keychain itself.
if [ -e "$KEYCHAIN_PATH" ]; then
  security delete-keychain "$KEYCHAIN_PATH" 2>/dev/null || rm -f "$KEYCHAIN_PATH" \
    || echo "::warning::Could not delete $KEYCHAIN_PATH."
fi

# 3. Exactly the profile files this job installed, by recorded path, and only
#    a *.mobileprovision inside a "Provisioning Profiles" directory — never
#    the directory, never a profile another job installed.
if [ -f "$STATE/installed-profiles.txt" ]; then
  while IFS= read -r profile; do
    [ -z "$profile" ] && continue
    case "$profile" in
      *"/Provisioning Profiles/"*.mobileprovision)
        rm -f -- "$profile" || echo "::warning::Could not remove $profile." ;;
      *) echo "::warning::Refusing to remove '$profile': not a provisioning profile path." ;;
    esac
  done < "$STATE/installed-profiles.txt"
fi

# 4. Everything else apple-signing wrote (.p8, asc config, decoded profiles,
#    any .p12 left by a failed import) lives in the state dir. Removed by a
#    literal relative path from RUNNER_TEMP, never by an expanded variable.
if cd -- "$RUNNER_TEMP"; then
  rm -rf -- ./apple-signing || echo "::warning::Could not remove the apple-signing state directory."
fi

echo "Signing material removed; keychain search list restored."
exit 0
