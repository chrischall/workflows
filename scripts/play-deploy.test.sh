#!/usr/bin/env bash
# Unit tests for the play-deploy composite action (Google Play: decode the
# shared upload keystore + service account, build the signed bundle, verify it,
# publish, clean up).
#
# Four nullnet apps (allotmint, curtaincall, encore, mcp-host-app) hand-rolled
# this, and every failure mode is quiet or lands late: a keystore that did not
# decode yields an UNSIGNED bundle that Play rejects only after the upload; a
# versionCode that repeats on a re-run is rejected and never forgotten; a
# versionCode scheme that changes under a repo can go BACKWARDS; and on the
# self-hosted Mac, whose workspace persists, a keystore left in the checkout is
# handed to the next job. So these pin those edges.
#
# The action keeps its bash in deploy.sh, which this runs byte-for-byte
# against a stub ./gradlew in a scratch workspace. It runs on Linux CI.
#
# Usage: bash scripts/play-deploy.test.sh
# (TEST_BASH=/bin/bash runs deploy.sh under macOS's bash 3.2, as encore's and
# mcp-host-app's self-hosted Mac may.)
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
ACTION="$HERE/.github/actions/play-deploy"
SCRIPT="$ACTION/deploy.sh"
TMP="$(mktemp -d)"
cleanup_tmp() { [ -n "${TMP:-}" ] && [ -d "$TMP" ] && find "$TMP" -depth -delete; }
trap cleanup_tmp EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

[ -f "$SCRIPT" ] || { echo "FAIL missing $SCRIPT"; exit 1; }

# --- action.yml shape --------------------------------------------------------
if ruby -ryaml -e '
    a = YAML.load_file(ARGV[0]); s = a["runs"]["steps"]
    abort("not composite") unless a["runs"]["using"] == "composite"
    abort("no step runs the sibling script") unless s.any? { |x| x["run"].to_s.include?("$GITHUB_ACTION_PATH/deploy.sh") }
    (a["inputs"] || {}).each { |k, v| abort("input #{k} is required with no default") if v["required"] && !v.key?("default") }
    want = {
      "keystore-env" => "PLAY_UPLOAD_KEYSTORE_JKS_B64",
      "store-password-env" => "PLAY_UPLOAD_KEYSTORE_PASSWORD",
      "key-password-env" => "PLAY_UPLOAD_KEY_PASSWORD",
      "service-account-env" => "PLAY_SERVICE_ACCOUNT_JSON_B64",
      "key-alias" => "encore-upload",
      "track" => "internal",
      "status" => "completed",
    }
    want.each { |k, v| abort("input #{k} default is #{a["inputs"][k] && a["inputs"][k]["default"].inspect}, want #{v}") unless a["inputs"][k] && a["inputs"][k]["default"] == v }
    clean = s.find { |x| x["run"].to_s.include?("deploy.sh\" cleanup") } or abort("no cleanup step")
    abort("cleanup step is not if: always()") unless clean["if"].to_s.include?("always()")
    abort("cleanup is not the last step") unless s.last.equal?(clean)
    pub = s.find { |x| x["uses"].to_s.start_with?("r0adkll/upload-google-play@") } or abort("no r0adkll publish step")
    abort("r0adkll step reads the wrong service account") unless pub["with"]["serviceAccountJson"].to_s.include?("service-account-path")
    %w[packageName track status releaseFiles].each { |k| abort("r0adkll step missing #{k}") unless pub["with"].key?(k) }
    art = s.find { |x| x["uses"].to_s.start_with?("actions/upload-artifact@") } or abort("no artifact step")
    abort("artifact upload must come BEFORE publish (bootstrap route)") unless s.index(art) < s.index(pub)
    s.each { |x| x["run"].to_s.scan(/\$\{\{\s*inputs\./) { abort("step #{x["name"]} interpolates an input into run:") } }
  ' "$ACTION/action.yml" 2>"$TMP/yerr"; then ok "action.yml: composite, defaults, cleanup last + always, artifact before publish, no inputs in run:"
else bad "action.yml shape" "$(cat "$TMP/yerr")"; fi

# --- fixtures ----------------------------------------------------------------
# A stub ./gradlew: records argv and the signing env it saw, and writes the
# bundle task's .aab (signed unless UNSIGNED=1).
make_gradlew() {
  cat > "$WS/gradlew" <<'STUB'
#!/usr/bin/env bash
{
  printf 'ARGS'; printf ' %s' "$@"; printf '\n'
  printf 'ENV UPLOAD_KEYSTORE_PATH=%s UPLOAD_KEYSTORE_PASSWORD=%s UPLOAD_KEY_PASSWORD=%s UPLOAD_KEY_ALIAS=%s PLAY_SERVICE_ACCOUNT_JSON_PATH=%s PROPS=%s\n' \
    "${UPLOAD_KEYSTORE_PATH:-}" "${UPLOAD_KEYSTORE_PASSWORD:-}" "${UPLOAD_KEY_PASSWORD:-}" "${UPLOAD_KEY_ALIAS:-}" "${PLAY_SERVICE_ACCOUNT_JSON_PATH:-}" "${MYAPP_KEYSTORE_PROPERTIES:-}"
} >> "$CALLS"
[ "${GRADLE_FAILS:-}" = 1 ] && exit 1
for a in "$@"; do
  case "$a" in
    *bundleRelease)
      mkdir -p "$(dirname "$AAB")"
      if [ "${UNSIGNED:-}" = 1 ]; then
        python3 -c 'import zipfile,sys; z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("base/dex/classes.dex","x"); z.close()' "$AAB"
      else
        python3 -c 'import zipfile,sys; z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("base/dex/classes.dex","x"); z.writestr("META-INF/UPLOAD.RSA","sig"); z.close()' "$AAB"
      fi ;;
  esac
done
exit 0
STUB
  chmod +x "$WS/gradlew"
}

new_case() {
  CASE="$(mktemp -d "$TMP/case.XXXXXX")"
  WS="$CASE/ws"; mkdir -p "$WS/android"
  export CALLS="$CASE/calls" RUNNER_TEMP="$CASE/runner-temp"
  mkdir -p "$RUNNER_TEMP"; : > "$CALLS"
  export GITHUB_OUTPUT="$CASE/out" GITHUB_ENV="$CASE/env" GITHUB_STEP_SUMMARY="$CASE/summary" GITHUB_WORKSPACE="$WS"
  : > "$GITHUB_OUTPUT"; : > "$GITHUB_ENV"; : > "$GITHUB_STEP_SUMMARY"
  export AAB="$WS/android/build/outputs/bundle/release/android-release.aab"
  make_gradlew
  unset UNSIGNED GRADLE_FAILS
  # The action's inputs, at their action.yml defaults.
  export SIGNING=env KEYSTORE_ENV=PLAY_UPLOAD_KEYSTORE_JKS_B64 \
         STORE_PASSWORD_ENV=PLAY_UPLOAD_KEYSTORE_PASSWORD KEY_PASSWORD_ENV=PLAY_UPLOAD_KEY_PASSWORD \
         SERVICE_ACCOUNT_ENV=PLAY_SERVICE_ACCOUNT_JSON_B64 KEY_ALIAS=encore-upload \
         PROPERTIES_FILE="" PROPERTIES_ENV="" PUBLISH=upload-google-play PACKAGE_NAME=app.example.demo \
         TRACK=internal STATUS=completed VERSION_CODE_IN="" VERSION_CODE_SCHEME=run-attempt \
         VERSION_NAME_IN="" VERSION_CODE_PROPERTY=versionCode VERSION_NAME_PROPERTY=versionName \
         GRADLE_TASK=:android:bundleRelease PUBLISH_TASK=:android:publishReleaseBundle GRADLE_FLAGS="" \
         AAB_PATH_IN=android/build/outputs/bundle/release/android-release.aab MAPPING_FILE="" \
         VERIFY_COMMAND="" APP_NAME="" ARTIFACT_NAME_IN="" RUN_NUMBER=42 RUN_ATTEMPT=2
  # The secrets, as the caller's step env carries them.
  PLAY_UPLOAD_KEYSTORE_JKS_B64="$(printf 'jks-bytes' | base64)"; export PLAY_UPLOAD_KEYSTORE_JKS_B64
  export PLAY_UPLOAD_KEYSTORE_PASSWORD="store-pw" PLAY_UPLOAD_KEY_PASSWORD="key-pw"
  PLAY_SERVICE_ACCOUNT_JSON_B64="$(printf '{"type":"service_account"}' | base64 | tr -d '\n')"; export PLAY_SERVICE_ACCOUNT_JSON_B64
}

# run SUBCOMMAND — run deploy.sh from the workspace (as a composite step does),
# carrying the previous steps' outputs the way action.yml wires them.
run() {
  ( cd "$WS" && \
    SERVICE_ACCOUNT_PATH="$(out service-account-path)" VERSION_CODE="$(out version-code)" \
    VERSION_NAME="$(out version-name)" \
    "${TEST_BASH:-bash}" "$SCRIPT" "$1" ) > "$CASE/stdout" 2>&1
}
out() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | tail -n1; }
leftovers() { find "$RUNNER_TEMP" "$WS/android" -name '*.jks' -o -name 'keystore.properties' -o -name 'play-sa.json' 2>/dev/null | grep -v '^$' || true; }

# ===========================================================================
# version code
# ===========================================================================
new_case
if run prepare && [ "$(out version-code)" = 4202 ]; then ok "run-attempt scheme: 42*100+2 = 4202"
else bad "run-attempt scheme" "got '$(out version-code)': $(cat "$CASE/stdout")"; fi

new_case; export VERSION_CODE_SCHEME=run-plus-1000
if run prepare && [ "$(out version-code)" = 1042 ]; then ok "run-plus-1000 scheme (encore, mcp-host-app): 42+1000 = 1042"
else bad "run-plus-1000 scheme" "got '$(out version-code)': $(cat "$CASE/stdout")"; fi

new_case; export VERSION_CODE_IN=777
if run prepare && [ "$(out version-code)" = 777 ]; then ok "explicit version-code wins"
else bad "explicit version-code" "got '$(out version-code)'"; fi

new_case; export RUN_ATTEMPT=100
if ! run prepare && grep -q 'collide' "$CASE/stdout"; then ok "run_attempt >= 100 refused (would collide with the next run)"
else bad "run_attempt 100 must fail" "$(cat "$CASE/stdout")"; fi

for badv in 0 '12a' '-3' "1
2"; do
  new_case; export VERSION_CODE_IN="$badv"
  if ! run prepare; then ok "bad version-code refused: $(printf '%q' "$badv")"
  else bad "bad version-code accepted" "$(printf '%q' "$badv")"; fi
done

new_case; export VERSION_CODE_SCHEME=run_number
if ! run prepare && grep -q 'version-code-scheme' "$CASE/stdout"; then ok "unknown version-code-scheme refused"
else bad "unknown scheme accepted" "$(cat "$CASE/stdout")"; fi

# ===========================================================================
# version name
# ===========================================================================
new_case; export VERSION_NAME_IN=v0.11.0
if run prepare && [ "$(out version-name)" = 0.11.0 ]; then ok "version-name strips a leading v (release-please tag)"
else bad "version-name v-strip" "got '$(out version-name)'"; fi

new_case; export VERSION_NAME_IN='1.2.3; rm -x'
if ! run prepare; then ok "version-name that is not X.Y.Z refused"
else bad "bad version-name accepted" "$(cat "$CASE/stdout")"; fi

# ===========================================================================
# input validation
# ===========================================================================
new_case; export PUBLISH=upload-google-play PACKAGE_NAME=""
if ! run prepare && grep -q 'package-name' "$CASE/stdout"; then ok "upload-google-play without package-name refused"
else bad "missing package-name accepted" "$(cat "$CASE/stdout")"; fi

new_case; export PUBLISH=scp
if ! run prepare; then ok "unknown publish mode refused"; else bad "unknown publish mode accepted" ""; fi

new_case; export STATUS=live
if ! run prepare; then ok "unknown status refused"; else bad "unknown status accepted" ""; fi

new_case; export TRACK='internal --x'
if ! run prepare; then ok "track with spaces refused"; else bad "bad track accepted" ""; fi

new_case; export SIGNING=file
if ! run prepare; then ok "unknown signing mode refused"; else bad "unknown signing mode accepted" ""; fi

new_case; export KEYSTORE_ENV='X;Y'
if ! run prepare; then ok "env-var-name input that is not an identifier refused"; else bad "bad env name accepted" ""; fi

new_case; export VERSION_CODE_PROPERTY='versionCode -Pevil=1'
if ! run prepare; then ok "Gradle property name with spaces refused"; else bad "bad property name accepted" ""; fi

# ===========================================================================
# signing material
# ===========================================================================
new_case; unset PLAY_UPLOAD_KEYSTORE_JKS_B64
if ! run prepare && grep -q 'PLAY_UPLOAD_KEYSTORE_JKS_B64 is not set' "$CASE/stdout"; then ok "missing keystore secret refused by name (no unsigned build)"
else bad "missing keystore accepted" "$(cat "$CASE/stdout")"; fi

new_case; export PLAY_UPLOAD_KEY_PASSWORD=""
if ! run prepare && grep -q 'PLAY_UPLOAD_KEY_PASSWORD is not set' "$CASE/stdout"; then ok "missing key password refused by name"
else bad "missing key password accepted" "$(cat "$CASE/stdout")"; fi

new_case; unset PLAY_SERVICE_ACCOUNT_JSON_B64
if ! run prepare && grep -q 'PLAY_SERVICE_ACCOUNT_JSON_B64 is not set' "$CASE/stdout"; then ok "missing service account refused when publishing"
else bad "missing service account accepted" "$(cat "$CASE/stdout")"; fi

new_case; unset PLAY_SERVICE_ACCOUNT_JSON_B64; export PUBLISH=none
if run prepare && [ -z "$(out service-account-path)" ]; then ok "publish none needs no service account"
else bad "publish none still wants the service account" "$(cat "$CASE/stdout")"; fi

new_case; export PLAY_SERVICE_ACCOUNT_JSON_B64='{"type":"service_account"}'
if ! run prepare && grep -qi 'not valid JSON' "$CASE/stdout"; then ok "service account stored un-encoded refused with a clear message"
else bad "un-encoded service account accepted" "$(cat "$CASE/stdout")"; fi

new_case
if run prepare; then
  ks="$RUNNER_TEMP/play-signing/upload.jks"; sa="$(out service-account-path)"
  if [ "$(cat "$ks")" = jks-bytes ] && [ "$sa" = "$RUNNER_TEMP/play-signing/play-sa.json" ] && [ -f "$sa" ]; then
    ok "env mode: keystore + service account decoded under RUNNER_TEMP"
  else bad "env mode decode" "ks=$(cat "$ks" 2>&1) sa=$sa"; fi
  perms="$(stat -c '%a' "$ks" 2>/dev/null || stat -f '%Lp' "$ks")"
  dperm="$(stat -c '%a' "$RUNNER_TEMP/play-signing" 2>/dev/null || stat -f '%Lp' "$RUNNER_TEMP/play-signing")"
  if [ "$perms" = 600 ] && [ "$dperm" = 700 ]; then ok "keystore 600 in a 700 dir"
  else bad "keystore perms" "file=$perms dir=$dperm"; fi
  if ! grep -q 'store-pw\|key-pw' "$GITHUB_ENV" "$GITHUB_OUTPUT"; then ok "passwords never written to GITHUB_ENV or outputs"
  else bad "password leaked to GITHUB_ENV/outputs" "$(cat "$GITHUB_ENV" "$GITHUB_OUTPUT")"; fi
else bad "env mode prepare" "$(cat "$CASE/stdout")"; fi

new_case; export SIGNING=properties PROPERTIES_ENV=MYAPP_KEYSTORE_PROPERTIES
if run prepare; then
  p="$RUNNER_TEMP/play-signing/keystore.properties"
  want="$(printf 'storeFile=upload-keystore.jks\nstorePassword=store-pw\nkeyAlias=encore-upload\nkeyPassword=key-pw')"
  if [ "$(cat "$p" 2>/dev/null)" = "$want" ] && [ "$(cat "$RUNNER_TEMP/play-signing/upload-keystore.jks")" = jks-bytes ]; then
    ok "properties mode (mcp-host-app): keystore.properties + keystore beside it under RUNNER_TEMP"
  else bad "properties mode content" "$(cat "$p" 2>&1)"; fi
  perms="$(stat -c '%a' "$p" 2>/dev/null || stat -f '%Lp' "$p")"
  [ "$perms" = 600 ] && ok "keystore.properties is 600" || bad "keystore.properties perms" "$perms"
else bad "properties mode prepare" "$(cat "$CASE/stdout")"; fi

new_case; export SIGNING=properties PROPERTIES_FILE=android/keystore.properties
if run prepare && [ -f "$WS/android/keystore.properties" ] && [ "$(cat "$WS/android/upload-keystore.jks")" = jks-bytes ]; then
  ok "properties mode (encore): properties-file relative to the workspace, keystore beside it"
else bad "encore properties path" "$(cat "$CASE/stdout")"; fi

# ===========================================================================
# build + verify
# ===========================================================================
new_case; export VERSION_NAME_IN=v0.11.0 GRADLE_FLAGS="--no-daemon --stacktrace"
run prepare
if run build; then
  args="$(grep '^ARGS' "$CALLS" | head -1)"
  if [ "$args" = "ARGS --no-daemon --stacktrace :android:bundleRelease -PversionCode=4202 -PversionName=0.11.0" ]; then
    ok "build: flags split into words, task, version properties"
  else bad "build argv" "$args"; fi
  envl="$(grep '^ENV' "$CALLS" | head -1)"
  if [ "$envl" = "ENV UPLOAD_KEYSTORE_PATH=$RUNNER_TEMP/play-signing/upload.jks UPLOAD_KEYSTORE_PASSWORD=store-pw UPLOAD_KEY_PASSWORD=key-pw UPLOAD_KEY_ALIAS=encore-upload PLAY_SERVICE_ACCOUNT_JSON_PATH= PROPS=" ]; then
    ok "env mode: Gradle sees the UPLOAD_* contract, not the service account"
  else bad "env mode Gradle env" "$envl"; fi
else bad "build" "$(cat "$CASE/stdout")"; fi

new_case; export VERSION_CODE_PROPERTY=androidVersionCode SIGNING=properties PROPERTIES_ENV=MYAPP_KEYSTORE_PROPERTIES
run prepare
if run build; then
  args="$(grep '^ARGS' "$CALLS" | head -1)"; envl="$(grep '^ENV' "$CALLS" | head -1)"
  if [ "$args" = "ARGS :android:bundleRelease -PandroidVersionCode=4202" ]; then ok "build: no version name passed when none given (release-please writes it in the tree)"
  else bad "build argv without version name" "$args"; fi
  case "$envl" in
    *"UPLOAD_KEYSTORE_PASSWORD= "*"PROPS=$RUNNER_TEMP/play-signing/keystore.properties") ok "properties mode: Gradle gets the properties path via properties-env, no passwords in env" ;;
    *) bad "properties mode Gradle env" "$envl" ;;
  esac
else bad "properties build" "$(cat "$CASE/stdout")"; fi

new_case; run prepare; export UNSIGNED=1
if ! run build && grep -q 'unsigned' "$CASE/stdout"; then ok "unsigned bundle fails the build step (before artifact/publish)"
else bad "unsigned bundle accepted" "$(cat "$CASE/stdout")"; fi

new_case; run prepare; export AAB_PATH_IN=android/build/outputs/bundle/release/nope.aab
if ! run build && grep -q 'nope.aab' "$CASE/stdout"; then ok "missing bundle at aab-path fails naming the path"
else bad "missing bundle accepted" "$(cat "$CASE/stdout")"; fi

new_case; run prepare; export GRADLE_FAILS=1
if ! run build; then ok "Gradle failure fails the build step"; else bad "Gradle failure swallowed" ""; fi

new_case; export VERIFY_COMMAND='echo "verify $AAB_PATH $VERSION_CODE" > "$RUNNER_TEMP/verified"; ./gradlew :android:verifyReleaseSerializers "-PversionCode=$VERSION_CODE"'
run prepare; run build
if run verify && [ "$(cat "$RUNNER_TEMP/verified")" = "verify android/build/outputs/bundle/release/android-release.aab 4202" ] \
   && grep -q 'ENV UPLOAD_KEYSTORE_PATH=.*upload.jks UPLOAD_KEYSTORE_PASSWORD=store-pw' <(grep -A1 verifyRelease "$CALLS"); then
  ok "verify-command runs with AAB_PATH, VERSION_CODE and the signing env"
else bad "verify-command" "$(cat "$CASE/stdout") / $(cat "$CALLS")"; fi

new_case; export VERIFY_COMMAND='false'
run prepare; run build
if ! run verify; then ok "failing verify-command fails the step"; else bad "verify failure swallowed" ""; fi

# ===========================================================================
# publish via Gradle (gradle-play-publisher)
# ===========================================================================
new_case; export PUBLISH=gradle VERSION_NAME_IN=1.2.3 GRADLE_FLAGS=--no-daemon
run prepare; run build; : > "$CALLS"
if run publish-gradle; then
  args="$(grep '^ARGS' "$CALLS")"; envl="$(grep '^ENV' "$CALLS")"
  if [ "$args" = "ARGS --no-daemon :android:publishReleaseBundle -PversionCode=4202 -PversionName=1.2.3" ] \
     && [[ "$envl" == *"PLAY_SERVICE_ACCOUNT_JSON_PATH=$RUNNER_TEMP/play-signing/play-sa.json "* ]]; then
    ok "publish gradle: publish-task with the same version properties + service account path"
  else bad "publish gradle argv/env" "$args / $envl"; fi
else bad "publish gradle" "$(cat "$CASE/stdout")"; fi

# ===========================================================================
# artifact name, summary, cleanup
# ===========================================================================
new_case; export MAPPING_FILE=android/build/outputs/mapping/release/mapping.txt
run prepare
paths="$(sed -n '/^artifact-paths<</,/^EOF/p' "$GITHUB_OUTPUT")"
if [ "$(out artifact-name)" = play-release-4202 ] && grep -qx 'android/build/outputs/bundle/release/android-release.aab' <<<"$paths" \
   && grep -qx 'android/build/outputs/mapping/release/mapping.txt' <<<"$paths"; then
  ok "artifact: default name carries the versionCode; paths = bundle + mapping"
else bad "artifact outputs" "$(cat "$GITHUB_OUTPUT")"; fi

new_case; export ARTIFACT_NAME_IN=allotmint-release APP_NAME=AllotMint VERSION_NAME_IN=0.11.0
run prepare
[ "$(out artifact-name)" = allotmint-release-4202 ] && ok "artifact-name gets -<versionCode> appended" || bad "artifact-name" "$(out artifact-name)"
run summary
if grep -q 'AllotMint' "$GITHUB_STEP_SUMMARY" && grep -q '0.11.0' "$GITHUB_STEP_SUMMARY" && grep -q '4202' "$GITHUB_STEP_SUMMARY" \
   && grep -q 'internal' "$GITHUB_STEP_SUMMARY"; then ok "summary: app, version, versionCode, track"
else bad "summary" "$(cat "$GITHUB_STEP_SUMMARY")"; fi

for mode in env properties-temp properties-workspace; do
  new_case
  case "$mode" in
    properties-temp) export SIGNING=properties ;;
    properties-workspace) export SIGNING=properties PROPERTIES_FILE=android/keystore.properties ;;
  esac
  run prepare
  touch "$WS/android/unrelated.jks"
  if run cleanup && [ "$(leftovers)" = "$WS/android/unrelated.jks" ] && [ ! -d "$RUNNER_TEMP/play-signing" ]; then
    ok "cleanup ($mode): every file this job wrote is gone, nothing else touched"
  else bad "cleanup ($mode)" "left: $(leftovers) / $(cat "$CASE/stdout")"; fi
done

new_case; export SIGNING=properties PROPERTIES_FILE=android/keystore.properties
unset PLAY_UPLOAD_KEY_PASSWORD
run prepare   # fails part-way, after the keystore may have been written
if run cleanup && [ -z "$(leftovers)" ]; then ok "cleanup after a failed prepare: nothing left, exits 0"
else bad "cleanup after failed prepare" "left: $(leftovers)"; fi

new_case
if run cleanup; then ok "cleanup with nothing to clean exits 0"; else bad "cleanup on a clean runner failed" "$(cat "$CASE/stdout")"; fi

echo
echo "play-deploy: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
