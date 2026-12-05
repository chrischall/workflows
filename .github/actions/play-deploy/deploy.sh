#!/usr/bin/env bash
# play-deploy: the bash behind action.yml, one subcommand per composite step.
#
#   prepare         validate inputs, resolve versionCode/versionName, decode the
#                   upload keystore (+ keystore.properties) and service account
#   build           ./gradlew <gradle-task>, then refuse an unsigned bundle
#   verify          run the caller's verify-command against the bundle
#   publish-gradle  ./gradlew <publish-task> (gradle-play-publisher repos)
#   summary         job summary
#   cleanup         remove every file prepare wrote; never fails
#
# Inputs arrive via env (action.yml maps them), never interpolated into this
# script. Secrets are read from env vars NAMED by the *_ENV inputs, because a
# composite action has no `secrets` context: the caller maps them on its step.
# Passwords are passed only to the Gradle processes that need them, never to
# $GITHUB_ENV or an output.
set -euo pipefail

SUB="${1:?usage: deploy.sh prepare|build|verify|publish-gradle|summary|cleanup}"

# matches VALUE REGEX — the WHOLE value (a grep on a pipe would accept any one
# line of a multi-line value).
matches() { [[ $1 =~ $2 ]]; }
die() { echo "::error::$*"; exit 1; }

SIGN_DIR="${RUNNER_TEMP:?RUNNER_TEMP is required}/play-signing"
WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"

SIGNING="${SIGNING:-env}"
KEY_ALIAS="${KEY_ALIAS:-encore-upload}"
PROPERTIES_FILE="${PROPERTIES_FILE:-}"
PROPERTIES_ENV="${PROPERTIES_ENV:-}"
PUBLISH="${PUBLISH:-upload-google-play}"
GRADLE_FLAGS="${GRADLE_FLAGS:-}"

# Where keystore.properties (properties mode) lives; the keystore sits beside
# it as upload-keystore.jks, matching `storeFile=upload-keystore.jks`.
props_path() {
  local p="${PROPERTIES_FILE:-$SIGN_DIR/keystore.properties}"
  case "$p" in /*) ;; *) p="$WORKSPACE/$p" ;; esac
  printf '%s\n' "$p"
}
keystore_path() {
  if [ "$SIGNING" = properties ]; then
    printf '%s/upload-keystore.jks\n' "$(dirname "$(props_path)")"
  else
    printf '%s/upload.jks\n' "$SIGN_DIR"
  fi
}

validate() {
  local n
  for n in KEYSTORE_ENV STORE_PASSWORD_ENV KEY_PASSWORD_ENV SERVICE_ACCOUNT_ENV; do
    matches "${!n:-}" '^[A-Za-z_][A-Za-z0-9_]*$' || die "$n must name an env var (got '${!n:-}')"
  done
  if [ -n "$PROPERTIES_ENV" ]; then
    matches "$PROPERTIES_ENV" '^[A-Za-z_][A-Za-z0-9_]*$' || die "properties-env must be an env var name (got '$PROPERTIES_ENV')"
  fi
  for n in VERSION_CODE_PROPERTY VERSION_NAME_PROPERTY; do
    matches "${!n:-}" '^[A-Za-z_][A-Za-z0-9_.]*$' || die "$n must be a Gradle property name (got '${!n:-}')"
  done
  matches "${GRADLE_TASK:-}" '^[A-Za-z0-9:_-]+$' || die "gradle-task must be a Gradle task path (got '${GRADLE_TASK:-}')"
  matches "${KEY_ALIAS}" '^[^[:space:]=]+$' || die "key-alias must be one word (got '$KEY_ALIAS')"
  matches "${AAB_PATH_IN:-}" '^[^[:cntrl:]]+$' || die "aab-path is required and must be one line"
  [ -z "${MAPPING_FILE:-}" ] || matches "$MAPPING_FILE" '^[^[:cntrl:]]+$' || die "mapping-file must be one line"
  [ -z "$PROPERTIES_FILE" ] || matches "$PROPERTIES_FILE" '^[^[:cntrl:]]+$' || die "properties-file must be one line"
  case "$SIGNING" in env|properties) ;; *) die "signing must be env or properties (got '$SIGNING')" ;; esac
  case "$PUBLISH" in
    upload-google-play)
      matches "${PACKAGE_NAME:-}" '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$' \
        || die "publish: upload-google-play needs package-name, e.g. app.nullnet.encore (got '${PACKAGE_NAME:-}')" ;;
    gradle)
      matches "${PUBLISH_TASK:-}" '^[A-Za-z0-9:_-]+$' || die "publish-task must be a Gradle task path (got '${PUBLISH_TASK:-}')" ;;
    none) ;;
    *) die "publish must be upload-google-play, gradle or none (got '$PUBLISH')" ;;
  esac
  matches "${TRACK:-}" '^[A-Za-z0-9_:-]+$' || die "track must be a Play track name (got '${TRACK:-}')"
  case "${STATUS:-}" in completed|draft|inProgress|halted) ;; *) die "status must be completed, draft, inProgress or halted (got '${STATUS:-}')" ;; esac
}

# require_secret VAR_NAME — the named env var must be non-empty.
require_secret() {
  [ -n "${!1:-}" ] || die "$1 is not set — map it on the play-deploy step's env: (refusing to build an unsigned or unpublishable release)."
}

# The env every Gradle process (build, verify, publish) gets for signing.
export_signing_env() {
  if [ "$SIGNING" = env ]; then
    export UPLOAD_KEYSTORE_PATH; UPLOAD_KEYSTORE_PATH="$(keystore_path)"
    export UPLOAD_KEYSTORE_PASSWORD="${!STORE_PASSWORD_ENV:-}"
    export UPLOAD_KEY_PASSWORD="${!KEY_PASSWORD_ENV:-}"
    export UPLOAD_KEY_ALIAS="$KEY_ALIAS"
  elif [ -n "$PROPERTIES_ENV" ]; then
    export "$PROPERTIES_ENV=$(props_path)"
  fi
}

gradle_version_args() {
  VERSION_ARGS=("-P$VERSION_CODE_PROPERTY=${VERSION_CODE:?VERSION_CODE is required}")
  [ -z "${VERSION_NAME:-}" ] || VERSION_ARGS+=("-P$VERSION_NAME_PROPERTY=$VERSION_NAME")
}

# run_gradle TASK — ./gradlew [flags] TASK version-args, with the signing env.
run_gradle() {
  local flags=()
  read -r -a flags <<< "$GRADLE_FLAGS" || true
  gradle_version_args
  ( export_signing_env; ./gradlew ${flags[@]+"${flags[@]}"} "$1" "${VERSION_ARGS[@]}" )
}

case "$SUB" in
  prepare)
    validate
    # --- versionCode ---------------------------------------------------------
    # Play requires a strictly increasing versionCode and never forgets one.
    # run_number belongs to the CALLING workflow file: renaming that file
    # resets it, so pass version-code explicitly once if you do.
    if [ -n "${VERSION_CODE_IN:-}" ]; then
      CODE="$VERSION_CODE_IN"
    else
      RUN_NUMBER="${RUN_NUMBER:?RUN_NUMBER is required}"; RUN_ATTEMPT="${RUN_ATTEMPT:?RUN_ATTEMPT is required}"
      case "${VERSION_CODE_SCHEME:-run-attempt}" in
        run-attempt)
          # Distinct across re-runs too. A 100th attempt would equal the next run's first.
          [ "$RUN_ATTEMPT" -lt 100 ] || die "run_attempt $RUN_ATTEMPT >= 100 would collide with run $((RUN_NUMBER + 1)); pass version-code explicitly."
          CODE=$(( RUN_NUMBER * 100 + RUN_ATTEMPT )) ;;
        run-plus-1000)
          # encore's and mcp-host-app's existing sequence. A re-run of the same
          # run repeats the code (Play rejects it): dispatch a new run instead.
          CODE=$(( RUN_NUMBER + 1000 )) ;;
        *) die "version-code-scheme must be run-attempt or run-plus-1000 (got '${VERSION_CODE_SCHEME:-}')" ;;
      esac
    fi
    matches "$CODE" '^[1-9][0-9]*$' || die "version-code must be a positive integer (got '$CODE')"
    [ "$CODE" -le 2100000000 ] || die "version-code $CODE exceeds Play's maximum 2100000000"

    NAME=""
    if [ -n "${VERSION_NAME_IN:-}" ]; then
      # release-please passes the tag (v1.2.3); a manual dispatch a bare version.
      NAME="${VERSION_NAME_IN#v}"
      matches "$NAME" '^[0-9]+\.[0-9]+\.[0-9]+$' || die "version-name must be X.Y.Z (got '$NAME')"
    fi

    # --- artifact ------------------------------------------------------------
    ART="${ARTIFACT_NAME_IN:-play-release}-$CODE"
    matches "$ART" '^[A-Za-z0-9._-]+$' || die "artifact-name may only hold letters, digits, . _ - (got '$ART')"

    # --- signing material ----------------------------------------------------
    # Every secret is checked BEFORE anything is written, so a missing one
    # leaves nothing behind. Without the keystore the repos' build files skip
    # the signingConfig and build an UNSIGNED bundle Play rejects after upload.
    require_secret "$KEYSTORE_ENV"
    require_secret "$STORE_PASSWORD_ENV"
    require_secret "$KEY_PASSWORD_ENV"
    [ "$PUBLISH" = none ] || require_secret "$SERVICE_ACCOUNT_ENV"

    umask 077
    mkdir -p "$SIGN_DIR"
    chmod 700 "$SIGN_DIR"
    KS="$(keystore_path)"
    if [ "$SIGNING" = properties ]; then
      PROPS="$(props_path)"
      mkdir -p "$(dirname "$PROPS")"
      printf '%s\n' "${!KEYSTORE_ENV}" | base64 --decode > "$KS"
      printf 'storeFile=upload-keystore.jks\nstorePassword=%s\nkeyAlias=%s\nkeyPassword=%s\n' \
        "${!STORE_PASSWORD_ENV}" "$KEY_ALIAS" "${!KEY_PASSWORD_ENV}" > "$PROPS"
      chmod 600 "$KS" "$PROPS"
    else
      printf '%s\n' "${!KEYSTORE_ENV}" | base64 --decode > "$KS"
      chmod 600 "$KS"
    fi
    [ -s "$KS" ] || die "$KEYSTORE_ENV decoded to an empty keystore — is the secret base64 of the .jks?"

    SA=""
    if [ "$PUBLISH" != none ]; then
      SA="$SIGN_DIR/play-sa.json"
      printf '%s\n' "${!SERVICE_ACCOUNT_ENV}" | base64 --decode > "$SA" 2>/dev/null || true
      chmod 600 "$SA"
      # Catch a secret stored wrong (e.g. pasted un-encoded) here, with a clear
      # message, rather than deep inside the upload where the error is opaque.
      python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$SA" 2>/dev/null \
        || die "$SERVICE_ACCOUNT_ENV is not valid JSON once decoded — is the secret base64 of the key.json?"
    fi

    DELIM="EOF_${RANDOM}${RANDOM}"
    {
      echo "version-code=$CODE"
      echo "version-name=$NAME"
      echo "service-account-path=$SA"
      echo "artifact-name=$ART"
      echo "artifact-paths<<$DELIM"
      printf '%s\n' "$AAB_PATH_IN"
      [ -z "${MAPPING_FILE:-}" ] || printf '%s\n' "$MAPPING_FILE"
      echo "$DELIM"
    } >> "$GITHUB_OUTPUT"
    echo "versionCode=$CODE versionName=${NAME:-<from the tree>} signing=$SIGNING publish=$PUBLISH"
    ;;

  build)
    validate
    run_gradle "$GRADLE_TASK"
    [ -f "$AAB_PATH_IN" ] || die "$GRADLE_TASK produced no bundle at $AAB_PATH_IN — check aab-path."
    # The signingConfig is conditional in every repo's build file, so a
    # keystore that failed to load or a wrong alias yields a silently UNSIGNED
    # bundle that uploads fine and is only rejected by Play afterwards.
    LISTING="$(unzip -l "$AAB_PATH_IN")"
    matches "$LISTING" 'META-INF/[^[:space:]]*\.(RSA|EC|DSA|rsa|ec|dsa)' \
      || die "$AAB_PATH_IN is unsigned — check the PLAY_UPLOAD_* secrets and key-alias ($KEY_ALIAS)."
    echo "Signed. versionCode=$VERSION_CODE versionName=${VERSION_NAME:-<from the tree>}"
    ;;

  verify)
    validate
    [ -n "${VERIFY_COMMAND:-}" ] || exit 0
    export AAB_PATH="$AAB_PATH_IN" VERSION_CODE="${VERSION_CODE:?}" VERSION_NAME="${VERSION_NAME:-}"
    export_signing_env
    bash -euo pipefail -c "$VERIFY_COMMAND"
    ;;

  publish-gradle)
    validate
    SA="${SERVICE_ACCOUNT_PATH:?service account path missing — did prepare run?}"
    # bundleRelease already ran, so this reuses that bundle and only uploads.
    ( export PLAY_SERVICE_ACCOUNT_JSON_PATH="$SA"; run_gradle "$PUBLISH_TASK" )
    ;;

  summary)
    APP="${APP_NAME:-${PACKAGE_NAME:-App}}"
    case "${PUBLISH}" in
      upload-google-play) WHERE="**Track:** ${TRACK:-} — **Status:** ${STATUS:-}" ;;
      gradle) WHERE="**Track:** set by the Gradle play {} block (published with \`${PUBLISH_TASK:-}\`)" ;;
      *) WHERE="**Not published** (publish: none) — the bundle is in the workflow artifacts" ;;
    esac
    {
      echo "## $APP → Google Play"
      echo
      echo "**Version:** ${VERSION_NAME:-from the tree} (versionCode ${VERSION_CODE:-unresolved})"
      [ -z "${PACKAGE_NAME:-}" ] || echo "**Package:** $PACKAGE_NAME"
      echo "$WHERE"
    } >> "$GITHUB_STEP_SUMMARY"
    ;;

  cleanup)
    # Never fails the job: it runs under if: always(), after the real outcome.
    # The self-hosted Mac's workspace persists between jobs, so a keystore
    # left in the checkout is handed to the next one. Literal paths only.
    set +e
    rm -f "$SIGN_DIR/upload.jks" "$SIGN_DIR/upload-keystore.jks" "$SIGN_DIR/keystore.properties" "$SIGN_DIR/play-sa.json"
    if [ "$SIGNING" = properties ]; then
      PROPS="$(props_path)"
      rm -f "$PROPS" "$(dirname "$PROPS")/upload-keystore.jks"
    fi
    [ ! -d "$SIGN_DIR" ] || rmdir "$SIGN_DIR" 2>/dev/null \
      || echo "::warning::$SIGN_DIR still holds files play-deploy did not write; left in place."
    exit 0
    ;;

  *) die "unknown subcommand '$SUB'" ;;
esac
