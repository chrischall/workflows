#!/usr/bin/env bash
# Unit tests for the Apple composite actions: apple-build-number,
# apple-signing, apple-signing-cleanup and asc-upload.
#
# Every one of them runs on the org's ONE self-hosted Mac, which is shared by
# every Apple repo and is not ephemeral. Their failure modes are quiet and land
# on the NEXT job: a keychain left in the user search list, a distribution
# .p12 or ASC .p8 left on disk, a provisioning profile another job installed
# deleted out from under it, a build number that repeats on a re-run (ASC
# rejects it only after a whole archive). So these pin the hygiene, not just
# the happy path.
#
# The actions keep their bash in a sibling .sh file that action.yml runs, so
# this executes the shipped scripts byte-for-byte against stub `security` and
# `asc` binaries. It runs on Linux CI: nothing here needs a real keychain.
#
# Usage: bash scripts/apple-actions.test.sh
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
ACTIONS="$HERE/.github/actions"
TMP="$(mktemp -d)"
cleanup_tmp() { [ -n "${TMP:-}" ] && [ -d "$TMP" ] && find "$TMP" -depth -delete; }
trap cleanup_tmp EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# The Mac runner's `shell: bash` may be macOS's /bin/bash 3.2, where an
# empty "${arr[@]}" under set -u is an error: run with TEST_BASH=/bin/bash there.
SH="${TEST_BASH:-bash}"

# --- fakes -----------------------------------------------------------------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/security" <<'STUB'
#!/usr/bin/env bash
echo "security $*" >> "$CALLS"
case "$1" in
  list-keychains)
    if [ "${4:-}" = "-s" ]; then
      shift 4; : > "$FAKE/searchlist"
      for k in "$@"; do printf '%s\n' "$k" >> "$FAKE/searchlist"; done
    else
      [ "${LIST_FAILS:-}" = 1 ] && exit 1
      while IFS= read -r k; do printf '    "%s"\n' "$k"; done < "$FAKE/searchlist"
    fi ;;
  create-keychain) for a in "$@"; do last="$a"; done; : > "$last" ;;
  delete-keychain) [ -f "$2" ] && rm -f "$2" ;;
  import)
    [ -f "$2" ] || { echo "no such p12 $2" >&2; exit 1; }
    cp "$2" "$FAKE/imported.$(basename "$2")" ;;
  set-key-partition-list) [ "${PARTITION_FAILS:-}" = 1 ] && exit 1 ;;
  find-identity) printf '  1) ABCDEF "Apple Distribution: Org (%s)"\n' "${FAKE_TEAM:-TEAM123456}" ;;
  cms) cat "$4" ;;
esac
exit 0
STUB

cat > "$TMP/bin/asc" <<'STUB'
#!/usr/bin/env bash
echo "asc $*" >> "$CALLS"
for a in "$@"; do
  if [ "$a" = "--help" ]; then
    case "$*" in
      "profiles download --help") printf '  --id\n  --output\n' ;;
      "publish testflight --help")
        [ "${OLD_ASC:-}" = 1 ] && { printf '  --app\n'; exit 0; }
        printf '  --app\n  --ipa\n  --pkg\n  --version\n  --build-number\n  --platform\n  --group\n  --upload-only\n  --wait\n  --output\n' ;;
      "testflight groups list --help") printf '  --app\n  --internal\n  --output\n' ;;
    esac
    exit 0
  fi
done
# Every real call must see ONLY the job's env credentials.
[ "${ASC_BYPASS_KEYCHAIN:-}" = 1 ] || { echo "asc called without ASC_BYPASS_KEYCHAIN" >&2; exit 9; }
case "$*" in
  "profiles download "*)
    id=""; out=""
    while [ $# -gt 0 ]; do case "$1" in --id) id="$2"; shift ;; --output) out="$2"; shift ;; esac; shift; done
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Name</key><string>P %s</string><key>UUID</key><string>uuid-%s</string></dict></plist>\n' "$id" "$id" > "$out" ;;
  "testflight groups list "*)
    if [ "${NO_GROUPS:-}" = 1 ]; then echo '{"data":[]}'; else echo '{"data":[{"id":"G1"},{"id":"G2"}]}'; fi ;;
  "publish testflight "*)
    [ "${UPLOAD_FAILS:-}" = 1 ] && { echo "upload failed" >&2; exit 3; }
    echo '{"publish":{"buildId":"BUILD-9","processingState":"VALID"}}' ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/security" "$TMP/bin/asc"
export PATH="$TMP/bin:$PATH"

plist_b64() { # plist_b64 UUID — a base64 "profile" whose cms decode is itself
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Name</key><string>B64</string><key>UUID</key><string>%s</string></dict></plist>\n' "$1" | base64 | tr -d '\n'
}

# new_case — fresh runner: RUNNER_TEMP, HOME, outputs, a search list with a
# login keychain AND a path with a space in it (must stay one argument).
new_case() {
  CASE="$(mktemp -d "$TMP/case.XXXXXX")"
  export FAKE="$CASE/fake" CALLS="$CASE/calls" RUNNER_TEMP="$CASE/runner-temp" HOME="$CASE/home"
  mkdir -p "$FAKE" "$RUNNER_TEMP" "$HOME"
  : > "$CALLS"
  printf '%s\n' "$HOME/Library/Keychains/login.keychain-db" "/Library/Keychains/My Shared.keychain" > "$FAKE/searchlist"
  cp "$FAKE/searchlist" "$FAKE/searchlist.orig"
  export GITHUB_OUTPUT="$CASE/out" GITHUB_ENV="$CASE/env" GITHUB_STEP_SUMMARY="$CASE/summary"
  : > "$GITHUB_OUTPUT"; : > "$GITHUB_ENV"; : > "$GITHUB_STEP_SUMMARY"
  export RUNNER_OS=macOS
  unset LIST_FAILS PARTITION_FAILS FAKE_TEAM OLD_ASC NO_GROUPS UPLOAD_FAILS
  # The action's inputs, at their action.yml defaults.
  export CERTIFICATES="DIST_CERT_P12_B64 DIST_CERT_PASSWORD" \
         TRUSTED_APPS="/usr/bin/codesign /usr/bin/security /usr/bin/productbuild" \
         PROFILE_IDS="" PROFILE_ENVS="" PROFILE_DIRS="" \
         ASC_API_KEY=true ASC_KEY_ID_ENV=ASC_KEY_ID ASC_ISSUER_ID_ENV=ASC_ISSUER_ID \
         ASC_PRIVATE_KEY_ENV=ASC_PRIVATE_KEY_B64 ASC_BIN="$TMP/bin/asc" \
         DEVELOPER_DIR_IN="" TEAM_ID=""
  # The secrets, as the caller's step env would carry them.
  DIST_CERT_P12_B64="$(printf 'dist-p12-bytes' | base64)"; export DIST_CERT_P12_B64
  export DIST_CERT_PASSWORD="dist-pw"
  DEV_CERT_P12_B64="$(printf 'dev-p12-bytes' | base64)"; export DEV_CERT_P12_B64
  export DEV_CERT_PASSWORD="dev-pw"
  export ASC_KEY_ID="KEY1234567" ASC_ISSUER_ID="issuer-uuid"
  ASC_PRIVATE_KEY_B64="$(printf -- '-----BEGIN PRIVATE KEY-----\nabc\n' | base64 | tr -d '\n')"; export ASC_PRIVATE_KEY_B64
  unset ASC_PRIVATE_KEY_PATH ASC_BYPASS_KEYCHAIN ASC_CONFIG_PATH
}

# Apply what a step wrote to $GITHUB_ENV, as the runner would for later steps.
load_env() { while IFS= read -r line; do [ -n "$line" ] && export "${line?}"; done < "$GITHUB_ENV"; }
out() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | tail -n1; }

SIGN="$ACTIONS/apple-signing/setup.sh"
CLEAN="$ACTIONS/apple-signing-cleanup/cleanup.sh"
UPLOAD="$ACTIONS/asc-upload/upload.sh"
BUILDNUM="$ACTIONS/apple-build-number/build-number.sh"
for f in "$SIGN" "$CLEAN" "$UPLOAD" "$BUILDNUM"; do
  [ -f "$f" ] || { bad "script exists: ${f#"$HERE"/}" "missing"; }
done
for a in apple-signing apple-signing-cleanup asc-upload apple-build-number; do
  y="$ACTIONS/$a/action.yml"
  if ruby -ryaml -e '
      a = YAML.load_file(ARGV[0]); s = a["runs"]["steps"]
      abort("not composite") unless a["runs"]["using"] == "composite"
      abort("no step runs the sibling script") unless s.any? { |x| x["run"].to_s.include?("$GITHUB_ACTION_PATH/") }
      (a["inputs"] || {}).each { |k, v| abort("input #{k} is required with no default (breaks every consumer on @main)") if v["required"] && !v.key?("default") && k != "app-id" }
    ' "$y" 2>"$TMP/yerr"; then ok "$a/action.yml is a composite action running its script"
  else bad "$a/action.yml shape" "$(cat "$TMP/yerr")"; fi
done

# ===========================================================================
# apple-build-number
# ===========================================================================
bn() { new_case; ( for kv in "$@"; do export "${kv?}"; done; "$SH" "$BUILDNUM" ) >"$CASE/log" 2>&1; }

bn RUN_NUMBER=42 RUN_ATTEMPT=3 BUILD_IN="" MARKETING_IN="v1.2.3"
[ "$(out build)" = 4203 ] && ok "build = run_number*100 + run_attempt" || bad "build number" "$(out build) $(cat "$CASE/log")"
[ "$(out marketing)" = 1.2.3 ] && ok "marketing strips a leading v" || bad "marketing" "$(out marketing)"

bn RUN_NUMBER=42 RUN_ATTEMPT=1 BUILD_IN="777" MARKETING_IN=""
[ "$(out build)" = 777 ] && ok "build_number override wins" || bad "override" "$(out build)"
grep -q '^marketing=' "$GITHUB_OUTPUT" && bad "no marketing output when none given" "$(cat "$GITHUB_OUTPUT")" || ok "blank marketing -> no marketing output"

if bn RUN_NUMBER=1 RUN_ATTEMPT=1 BUILD_IN='1; rm x' MARKETING_IN=""; then bad "non-numeric override refused" "$(cat "$CASE/log")"
else ok "non-numeric build override fails"; fi
if bn RUN_NUMBER=1 RUN_ATTEMPT=1 BUILD_IN=$'12\nrm -rf x' MARKETING_IN=""; then bad "multi-line build override refused" "$(cat "$CASE/log")"
else ok "multi-line build override fails (whole-value match)"; fi
if bn RUN_NUMBER=1 RUN_ATTEMPT=1 BUILD_IN="" MARKETING_IN='1.2'; then bad "marketing X.Y refused" "$(cat "$CASE/log")"
else ok "marketing that is not X.Y.Z fails"; fi
if bn RUN_NUMBER=1 RUN_ATTEMPT=100 BUILD_IN="" MARKETING_IN=""; then bad "attempt >= 100 refused" "$(cat "$CASE/log")"
else ok "run_attempt >= 100 fails (would collide with the next run_number)"; fi

# ===========================================================================
# apple-signing: the happy path
# ===========================================================================
new_case
export PROFILE_IDS=$'PROF1\nPROF2' CERTIFICATES=$'DIST_CERT_P12_B64 DIST_CERT_PASSWORD\nDEV_CERT_P12_B64 DEV_CERT_PASSWORD' \
       DEVELOPER_DIR_IN="$CASE" TEAM_ID=TEAM123456
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then ok "signing setup succeeds"; else bad "signing setup succeeds" "$(cat "$CASE/log")"; fi
KC="$(out keychain-path)"
[ -n "$KC" ] && [ -f "$KC" ] && case "$KC" in "$RUNNER_TEMP"/*) true ;; *) false ;; esac \
  && ok "keychain created under RUNNER_TEMP" || bad "keychain path" "$KC"
[ "$(head -n1 "$FAKE/searchlist")" = "$KC" ] && ok "job keychain prepended to the search list" || bad "prepend" "$(cat "$FAKE/searchlist")"
[ "$(tail -n +2 "$FAKE/searchlist")" = "$(cat "$FAKE/searchlist.orig")" ] \
  && ok "existing search-list entries kept, a spaced path still one entry" || bad "existing entries" "$(cat "$FAKE/searchlist")"
grep -q 'security default-keychain' "$CALLS" && bad "never touches the default keychain" "$(grep default "$CALLS")" || ok "default keychain never changed"
grep -q 'security login-keychain' "$CALLS" && bad "never touches the login keychain" "x" || ok "login keychain never changed"
[ "$(grep -c '^security import' "$CALLS")" = 2 ] && ok "both certificates imported" || bad "imports" "$(grep import "$CALLS")"
grep -q -- '^security import.* -A' "$CALLS" && bad "imports never use -A (any app may use the key)" "$(grep import "$CALLS")" \
  || ok "imports never use -A"
grep -q -- '^security import.*-T /usr/bin/codesign -T /usr/bin/security -T /usr/bin/productbuild' "$CALLS" \
  && ok "imports trust exactly the listed tools (-T)" || bad "-T list" "$(grep import "$CALLS")"
grep -q -- '-P dist-pw' "$CALLS" && grep -q -- '-P dev-pw' "$CALLS" && ok "each cert imported with its own password" || bad "passwords" "$(grep import "$CALLS")"
[ "$(cat "$FAKE/imported.cert1.p12" 2>/dev/null)" = dist-p12-bytes ] && ok "p12 decoded from base64" || bad "p12 decode" "$(ls "$FAKE")"
ls "$RUNNER_TEMP"/apple-signing/*.p12 >/dev/null 2>&1 && bad "decoded .p12 files removed after import" "$(ls "$RUNNER_TEMP/apple-signing")" \
  || ok "decoded .p12 files removed after import"
grep -q 'security set-key-partition-list -S apple-tool:,apple: -s -k' "$CALLS" && ok "partition list set" || bad "partition" "$(cat "$CALLS")"
grep -q '^security set-keychain-settings -lut 21600' "$CALLS" && ok "keychain auto-locks (-lut 21600)" || bad "settings" "$(cat "$CALLS")"
grep -q -- 'dist-pw' "$CALLS" && ! grep -q 'add-mask' "$CASE/log" && bad "keychain password masked" "$(cat "$CASE/log")" || ok "keychain password masked"

# Order: search list recorded before the keychain exists, so a failure
# anywhere after still leaves cleanup something to restore.
first_list=$(grep -n '^security list-keychains -d user$' "$CALLS" | head -n1 | cut -d: -f1)
create=$(grep -n '^security create-keychain' "$CALLS" | cut -d: -f1)
[ -n "$first_list" ] && [ "$first_list" -lt "$create" ] && ok "search list recorded before create-keychain" || bad "record order" "$(cat "$CALLS")"

load_env
P8="$(out asc-private-key-path)"
[ -f "$P8" ] && [ "$(basename "$P8")" = AuthKey_KEY1234567.p8 ] && ok "ASC .p8 written as AuthKey_<id>.p8" || bad "p8" "$P8"
[ "$ASC_PRIVATE_KEY_PATH" = "$P8" ] && [ "$ASC_KEY_ID" = KEY1234567 ] && [ "$ASC_ISSUER_ID" = issuer-uuid ] \
  && ok "ASC key exported to later steps" || bad "asc env" "$(cat "$GITHUB_ENV")"
[ "${ASC_BYPASS_KEYCHAIN:-}" = 1 ] && case "${ASC_CONFIG_PATH:-}" in "$RUNNER_TEMP"/*) true ;; *) false ;; esac \
  && ok "asc isolated from the Mac's stored login (bypass + job-local config)" || bad "asc isolation" "$(cat "$GITHUB_ENV")"
[ ! -e "$ASC_CONFIG_PATH" ] && ok "job-local asc config starts empty" || bad "asc config empty" "$ASC_CONFIG_PATH"
perm=$(stat -c '%a' "$P8" 2>/dev/null || stat -f '%Lp' "$P8")
[ "$perm" = 600 ] && ok ".p8 is owner-only" || bad ".p8 mode" "$perm"
[ "${DEVELOPER_DIR:-}" = "$CASE" ] && ok "DEVELOPER_DIR exported" || bad "DEVELOPER_DIR" "$(cat "$GITHUB_ENV")"

MD="$HOME/Library/MobileDevice/Provisioning Profiles"
UD="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
[ -f "$MD/uuid-PROF1.mobileprovision" ] && [ -f "$UD/uuid-PROF2.mobileprovision" ] \
  && ok "profiles downloaded by id, installed by UUID in both Xcode dirs" || bad "profiles" "$(find "$HOME" -type f)"
[ "$(out profile-uuids)" = "uuid-PROF1 uuid-PROF2" ] && ok "profile-uuids output" || bad "uuids" "$(out profile-uuids)"
grep -q 'asc profiles download --id PROF1' "$CALLS" && ok "asc downloads profiles with the job's key" || bad "asc download" "$(cat "$CALLS")"
SIGN_STATE="$RUNNER_TEMP"; SIGN_KC="$KC"

# ---- cleanup after the happy path -----------------------------------------
# Simulate the owner adding a keychain mid-job: cleanup must keep it.
printf '%s\n' "/Users/owner/added-mid-job.keychain" >> "$FAKE/searchlist"
# And a profile some OTHER job installed: cleanup must never remove it.
touch "$MD/someone-elses.mobileprovision"
if "$SH" "$CLEAN" >"$CASE/clog" 2>&1; then ok "cleanup exits 0"; else bad "cleanup exits 0" "$(cat "$CASE/clog")"; fi
[ ! -e "$SIGN_KC" ] && ok "job keychain deleted" || bad "keychain deleted" "$SIGN_KC"
grep -qx "$SIGN_KC" "$FAKE/searchlist" && bad "job keychain removed from search list" "$(cat "$FAKE/searchlist")" \
  || ok "job keychain removed from search list"
grep -qx "/Library/Keychains/My Shared.keychain" "$FAKE/searchlist" && grep -qx "/Users/owner/added-mid-job.keychain" "$FAKE/searchlist" \
  && ok "other search-list entries (incl. one added mid-job) kept" || bad "kept entries" "$(cat "$FAKE/searchlist")"
[ ! -e "$MD/uuid-PROF1.mobileprovision" ] && [ ! -e "$UD/uuid-PROF2.mobileprovision" ] && ok "installed profiles removed" \
  || bad "profiles removed" "$(find "$HOME" -type f)"
[ -e "$MD/someone-elses.mobileprovision" ] && ok "another job's profile left alone" || bad "foreign profile" "deleted"
[ -d "$MD" ] && ok "profile directory itself left alone" || bad "profile dir" "deleted"
[ ! -e "$SIGN_STATE/apple-signing" ] && ok "state dir (.p8, asc config) removed" || bad "state dir" "$(find "$SIGN_STATE" -type f)"

# Idempotent: a second cleanup (or one after a setup that never ran) is a no-op.
if "$SH" "$CLEAN" >"$CASE/clog2" 2>&1; then ok "second cleanup exits 0"; else bad "second cleanup" "$(cat "$CASE/clog2")"; fi
new_case
if "$SH" "$CLEAN" >"$CASE/clog" 2>&1 && [ "$(cat "$FAKE/searchlist")" = "$(cat "$FAKE/searchlist.orig")" ]; then
  ok "cleanup with no setup is a no-op"; else bad "cleanup no setup" "$(cat "$CASE/clog") $(cat "$FAKE/searchlist")"; fi

# ===========================================================================
# apple-signing: failure paths leave the Mac clean once cleanup runs
# ===========================================================================
new_case
export PROFILE_IDS="PROF1"
unset DIST_CERT_PASSWORD
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then bad "missing cert password fails" "$(cat "$CASE/log")"
else
  grep -q 'DIST_CERT_PASSWORD' "$CASE/log" && ok "missing secret fails, naming the env var" || bad "names the var" "$(cat "$CASE/log")"
fi
"$SH" "$CLEAN" >/dev/null 2>&1
[ "$(cat "$FAKE/searchlist")" = "$(cat "$FAKE/searchlist.orig")" ] && [ ! -e "$RUNNER_TEMP/apple-signing" ] \
  && ok "failed setup + cleanup leaves search list and RUNNER_TEMP as found" || bad "fail cleanup" "$(cat "$FAKE/searchlist"); $(find "$RUNNER_TEMP")"

new_case
export TEAM_ID=OTHERTEAM1
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then bad "identity from another team fails" "$(cat "$CASE/log")"
else ok "identity from another team fails"; fi
"$SH" "$CLEAN" >/dev/null 2>&1
[ "$(cat "$FAKE/searchlist")" = "$(cat "$FAKE/searchlist.orig")" ] && ! ls "$RUNNER_TEMP"/apple-signing >/dev/null 2>&1 \
  && ok "keychain of a failed team check is cleaned" || bad "team cleanup" "$(cat "$FAKE/searchlist")"

new_case
export DIST_CERT_P12_B64=""
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then bad "empty p12 secret fails" "$(cat "$CASE/log")"; else ok "empty p12 secret fails"; fi

new_case
export CERTIFICATES='DIST_CERT_P12_B64 $(touch pwned)'
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then bad "malformed env-var name refused" "$(cat "$CASE/log")"
else ok "malformed env-var name refused"; fi
[ ! -e pwned ] && [ ! -e "$RUNNER_TEMP/pwned" ] && ok "env-var name is never evaluated" || bad "eval" "pwned exists"

new_case
export PARTITION_FAILS=1
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then
  grep -q '::warning::' "$CASE/log" && ok "partition-list failure warns, does not fail" || bad "partition warn" "$(cat "$CASE/log")"
else bad "partition-list failure is non-fatal" "$(cat "$CASE/log")"; fi

new_case
export RUNNER_OS=Linux
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then bad "refuses a non-macOS runner" "$(cat "$CASE/log")"; else ok "refuses a non-macOS runner"; fi

new_case
"$SH" "$SIGN" >/dev/null 2>&1
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then bad "second setup in one job refused" "$(cat "$CASE/log")"
else ok "second setup in one job refused (would orphan the first keychain)"; fi

# base64 profiles, no ASC key at all (e.g. a Developer ID / notarytool job).
new_case
export ASC_API_KEY=false PROFILE_ENVS="MY_PROFILE_B64" CERTIFICATES="DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD"
DEVELOPER_ID_P12_BASE64="$(printf 'devid' | base64)"; export DEVELOPER_ID_P12_BASE64
export DEVELOPER_ID_P12_PASSWORD=devid-pw
MY_PROFILE_B64="$(plist_b64 b64-uuid)"; export MY_PROFILE_B64
unset ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_B64
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then ok "asc-api-key=false needs no ASC secrets"; else bad "no asc" "$(cat "$CASE/log")"; fi
[ -f "$HOME/Library/MobileDevice/Provisioning Profiles/b64-uuid.mobileprovision" ] && ok "base64 profile installed by UUID" \
  || bad "b64 profile" "$(find "$HOME" -type f)"
grep -q 'ASC_PRIVATE_KEY_PATH' "$GITHUB_ENV" && bad "no ASC env when disabled" "$(cat "$GITHUB_ENV")" || ok "no ASC env exported when disabled"
grep -q '^asc ' "$CALLS" && bad "asc never called when disabled" "$(cat "$CALLS")" || ok "asc never called when disabled"

new_case
export ASC_API_KEY=false PROFILE_IDS="PROF1"
if "$SH" "$SIGN" >"$CASE/log" 2>&1; then bad "profile-ids without the ASC key fails" "$(cat "$CASE/log")"
else ok "profile-ids without the ASC key fails"; fi

# Pre-existing profile with the same UUID: used, never recorded, never removed.
new_case
export PROFILE_IDS="PROF1"
mkdir -p "$HOME/Library/MobileDevice/Provisioning Profiles"
echo mine > "$HOME/Library/MobileDevice/Provisioning Profiles/uuid-PROF1.mobileprovision"
"$SH" "$SIGN" >"$CASE/log" 2>&1; "$SH" "$CLEAN" >/dev/null 2>&1
[ "$(cat "$HOME/Library/MobileDevice/Provisioning Profiles/uuid-PROF1.mobileprovision" 2>/dev/null)" = mine ] \
  && ok "a profile already installed is left as found" || bad "pre-existing profile" "removed or overwritten"

# Cleanup when the search list cannot be read: falls back to the recorded one.
new_case
"$SH" "$SIGN" >/dev/null 2>&1
export LIST_FAILS=1
"$SH" "$CLEAN" >"$CASE/clog" 2>&1; rc=$?
[ $rc = 0 ] && [ "$(cat "$FAKE/searchlist")" = "$(cat "$FAKE/searchlist.orig")" ] \
  && ok "unreadable search list -> restore the recorded original" || bad "fallback" "rc=$rc $(cat "$FAKE/searchlist")"

# Cleanup refuses to delete a recorded path outside a Provisioning Profiles dir.
new_case
"$SH" "$SIGN" >/dev/null 2>&1
echo precious > "$CASE/precious.txt"
printf '%s\n' "$CASE/precious.txt" >> "$RUNNER_TEMP/apple-signing/installed-profiles.txt"
"$SH" "$CLEAN" >"$CASE/clog" 2>&1
[ -f "$CASE/precious.txt" ] && ok "cleanup only removes *.mobileprovision in a Provisioning Profiles dir" || bad "containment" "deleted"

# ===========================================================================
# asc-upload
# ===========================================================================
up_case() {
  new_case; "$SH" "$SIGN" >/dev/null 2>&1; load_env
  export APP_ID=123456 IPA="$CASE/App.ipa" PKG="" GROUP="" PLATFORM="" VERSION="" BUILD_NUMBER="" WAIT=true
  : > "$IPA"
}

up_case
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then ok "ipa upload succeeds"; else bad "ipa upload" "$(cat "$CASE/log")"; fi
grep -q "asc publish testflight --app 123456 --ipa $IPA --upload-only --wait --output json" "$CALLS" \
  && ok "no group -> --upload-only" || bad "upload-only" "$(grep publish "$CALLS")"
[ "$(out build-id)" = BUILD-9 ] && [ "$(out processing-state)" = VALID ] && ok "build-id + processing-state outputs" || bad "outputs" "$(cat "$GITHUB_OUTPUT")"
[ -f "$(out result-json)" ] && ok "result-json written" || bad "result json" "$(out result-json)"

up_case; export GROUP=internal
"$SH" "$UPLOAD" >"$CASE/log" 2>&1
grep -q 'asc testflight groups list --app 123456 --internal --output json' "$CALLS" && grep -q -- '--group G1,G2' "$CALLS" \
  && ok "group=internal resolves every internal group" || bad "internal" "$(cat "$CALLS")"

up_case; export GROUP=internal NO_GROUPS=1
"$SH" "$UPLOAD" >"$CASE/log" 2>&1; rc=$?
[ $rc = 0 ] && grep -q -- '--upload-only' "$CALLS" && grep -q '::warning::' "$CASE/log" \
  && ok "no internal groups -> upload-only with a warning" || bad "no groups" "rc=$rc $(cat "$CASE/log")"

up_case; export GROUP="abc-uuid"
"$SH" "$UPLOAD" >"$CASE/log" 2>&1
grep -q -- '--group abc-uuid' "$CALLS" && ok "explicit group id passed through" || bad "explicit group" "$(grep publish "$CALLS")"

up_case; export IPA="" PKG="$CASE/App.pkg" PLATFORM=MAC_OS VERSION=1.2.3 BUILD_NUMBER=4201
: > "$PKG"
"$SH" "$UPLOAD" >"$CASE/log" 2>&1
grep -q -- "--pkg $PKG --version 1.2.3 --build-number 4201 --platform MAC_OS" "$CALLS" && ok "pkg upload passes version/build/platform" \
  || bad "pkg" "$(grep publish "$CALLS") $(cat "$CASE/log")"

up_case; export IPA="" PKG="$CASE/App.pkg"; : > "$PKG"
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then bad "pkg without version/build/platform fails" "$(cat "$CASE/log")"; else ok "pkg without version/build/platform fails"; fi

up_case; export PKG="$CASE/App.pkg"; : > "$PKG"
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then bad "both ipa and pkg fails" "$(cat "$CASE/log")"; else ok "both ipa and pkg fails"; fi

up_case; export IPA="$CASE/missing.ipa"
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then bad "missing ipa fails" "$(cat "$CASE/log")"; else ok "missing ipa fails before asc"; fi

up_case; unset ASC_PRIVATE_KEY_PATH
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then bad "no ASC key fails" "$(cat "$CASE/log")"
else grep -q 'apple-signing' "$CASE/log" && ok "no ASC key -> fails pointing at apple-signing" || bad "points at apple-signing" "$(cat "$CASE/log")"; fi

up_case; export OLD_ASC=1
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then bad "asc missing a flag fails early" "$(cat "$CASE/log")"
else ! grep -q '^asc publish testflight --app' "$CALLS" && ok "asc missing a flag fails before uploading" || bad "early" "$(cat "$CALLS")"; fi

up_case; export UPLOAD_FAILS=1
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then bad "failed upload fails the step" "$(cat "$CASE/log")"; else ok "failed upload fails the step"; fi

up_case; export APP_ID='1; rm -rf /'
if "$SH" "$UPLOAD" >"$CASE/log" 2>&1; then bad "non-numeric app id refused" "$(cat "$CASE/log")"; else ok "non-numeric app id refused"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
