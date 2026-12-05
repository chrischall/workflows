#!/usr/bin/env bash
# apple-build-number: CFBundleVersion = run_number*100 + run_attempt.
# Strictly increasing across runs AND re-runs of one run (TestFlight rejects a
# build <= the last one, ITMS-90189, and only after the whole archive+upload).
# Inputs arrive via env, never interpolated into this script.
set -euo pipefail

# matches VALUE REGEX — the WHOLE value (a grep on a pipe would accept any one
# line of a multi-line value, and races SIGPIPE under pipefail).
matches() { [[ $1 =~ $2 ]]; }

RUN_NUMBER="${RUN_NUMBER:?RUN_NUMBER is required}"
RUN_ATTEMPT="${RUN_ATTEMPT:?RUN_ATTEMPT is required}"
BUILD_IN="${BUILD_IN:-}"
MARKETING_IN="${MARKETING_IN:-}"

if [ -n "$BUILD_IN" ]; then
  BUILD="$BUILD_IN"
else
  # A 100th attempt would produce the same number as the next run's first.
  if [ "$RUN_ATTEMPT" -ge 100 ]; then
    echo "::error::run_attempt $RUN_ATTEMPT >= 100 would collide with run $((RUN_NUMBER + 1)); pass build-number explicitly."
    exit 1
  fi
  BUILD=$(( RUN_NUMBER * 100 + RUN_ATTEMPT ))
fi
if ! matches "$BUILD" '^[1-9][0-9]*$'; then
  echo "::error::build number must be a positive integer (got '$BUILD')"
  exit 1
fi
echo "build=$BUILD" >> "$GITHUB_OUTPUT"

if [ -n "$MARKETING_IN" ]; then
  # release-please passes the tag (v1.2.3); a manual dispatch a bare version.
  MARKETING="${MARKETING_IN#v}"
  if ! matches "$MARKETING" '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "::error::marketing version must be X.Y.Z (got '$MARKETING')"
    exit 1
  fi
  echo "marketing=$MARKETING" >> "$GITHUB_OUTPUT"
  echo "Version $MARKETING (build $BUILD)"
else
  echo "Build $BUILD"
fi
