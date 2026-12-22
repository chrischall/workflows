#!/usr/bin/env bash
# Unit tests for `rollout.sh --check`, the drift detector.
#
# --check is the one mode with a single external dependency (`gh`), so it can be
# tested hermetically: stub `gh` on PATH and run the REAL script against a fake
# fleet root. The fake root is a directory holding a fixture fleet.json, a
# symlink to the real templates/, and a symlink to the real scripts/rollout.sh —
# the script derives its own HERE from `dirname $0`, so this exercises the
# shipped file byte-for-byte with no test-only hooks in it.
#
# Usage: bash scripts/rollout.test.sh
set -uo pipefail   # deliberately no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

# --- fake fleet root -------------------------------------------------------
ROOT="$TMP/root"
mkdir -p "$ROOT/scripts"
ln -s "$HERE/scripts/rollout.sh" "$ROOT/scripts/rollout.sh"
ln -s "$HERE/templates" "$ROOT/templates"
# Real defaults, one synthetic repo: FAKE/x takes the default stub set
# (auto-merge, ci, claude, pr-auto-review, release-please and the rest), which
# is what makes "report EVERY drifted stub" testable at all.
# FAKE/z exists only to exercise the NEGATIVE render paths: with a non-standard
# ci mode neither ci.yml nor ci-fork-status.yml may be produced. Without it the
# "and never without it" half of case I was asserted by the case name and
# tested by nothing.
# FAKE/y exists only to exercise the ci_dispatch opt-in: the render path that
# adds `workflow_dispatch:` to ci.yml is conditional, and both branches have to
# be pinned — an always-on trigger would silently drift all 60 standard-CI
# repos, and an always-off one would silently drop the escape hatch the repo
# that opted in is relying on.
# FAKE/s opts into sanitize_release_message, which is the only way to pin the
# render in BOTH directions. The off path deletes a sed RANGE — `with:`
# through the value line — and an unterminated range runs to end of file,
# which here would eat the `secrets:` block that arms every merge in 80
# repos. The on path has to keep the whole block. Neither is observable
# from the other.
# FAKE/g is a gradle repo: its dependabot config must watch gradle, never npm.
# FAKE/m is curtaincall-shaped: a gradle root plus npm projects in
# subdirectories (`dependabot_extra`), with an ignore fragment that must stay
# on the gradle entry. FAKE/ma is the same on the actions-only variant, and
# FAKE/mbad / FAKE/mdir exist only to prove a bad extra fails loudly.
# FAKE/mroot's extras share the ROOT ecosystem, so they must merge into the
# root npm entry (`directories: [/, ...]`); FAKE/mdup, mtwice, mdots and meco
# are the #310 review nits: a duplicate of the root, a repeated extra, a `..`
# segment and an ecosystem name that is not `[a-z-]+`.
# FAKE/mx is FAKE/m plus `dependabot_extra_ignore`: a hold on the SEPARATE
# npm extra entry, which the root `dependabot_ignore` never reaches. FAKE/mxbad,
# mxfmt, mxtwice, mxnone and mxroot exist only to prove a bad one fails
# loudly: an unknown fragment, no `<ecosystem>:` prefix, one ecosystem named
# twice, no extra entry in that ecosystem, and an ecosystem whose extras merged
# into the root entry.
# FAKE/sw is a SwiftPM package and FAKE/uv a uv-managed Python project
# (fleet-audit#360, #640): both used to fall through to the actions-only
# variant, which is valid config that watches none of their dependencies.
# FAKE/swi is FAKE/sw with a dependabot_ignore hold.
# FAKE/n opts out of both repo-config templates, which is the only way to prove
# an opt-out renders NOTHING rather than an empty file.
# FAKE/gl is a plain `lockfix: gradle` repo (curtaincall-shaped), the control
# that proves a repo without `lockfix_gradle_tasks` renders exactly as before.
# FAKE/gv opts into `lockfix: gradle-verify`; FAKE/gvempty, gvstray and gvnone
# exist only to prove the two misconfigurations fail loudly: gradle-verify
# with no task list, and a task list on a repo whose lockfix never reads it.
# FAKE/fpx opts into `lockfix: fpx-setup`.
# FAKE/p is a pre-1.0 repo: it sets the two optional release-please keys the
# template does not carry, and leaves both include-*-in-tag UNSET, so "empty
# means absent" is exercised in both directions against FAKE/x's defaults.
# (Keep prose OUT of the jq program: jq eats `#` to end-of-line, and an
# apostrophe there closes the surrounding shell quote.)
jq '{defaults: .defaults,
     repos: [{repo: "FAKE/x", package_name: "fake-x", reusable_release: "",
              version_files: "src/version.ts"},
             {repo: "FAKE/y", ci_dispatch: "true", package_name: "fake-y"},
             {repo: "FAKE/s", sanitize_release_message: "true", ci: "none",
              release: "none", package_name: "fake-s"},
             {repo: "FAKE/t", auto_merge_event: "pull_request_target",
              ci: "none", release: "none", package_name: "fake-t"},
             {repo: "FAKE/badevent", auto_merge_event: "push", ci: "none",
              release: "none", package_name: "fake-badevent"},
             {repo: "FAKE/z", ci: "none", package_name: "fake-z"},
             {repo: "FAKE/g", dependabot: "gradle", ci: "none", release: "none",
              package_name: "fake-g"},
             {repo: "FAKE/a", dependabot: "actions", ci: "none", release: "none",
              package_name: "fake-a"},
             {repo: "FAKE/i", dependabot_ignore: "vitest-major", ci: "none",
              release: "none", package_name: "fake-i"},
             {repo: "FAKE/bad", dependabot_ignore: "no-such-fragment",
              ci: "none", release: "none", package_name: "fake-bad"},
             {repo: "FAKE/p", ci: "none", release: "none",
              package_name: "fake-p", bump_minor_pre_major: "true",
              initial_version: "0.1.0", include_v_in_tag: "",
              include_component_in_tag: ""},
             {repo: "FAKE/m", dependabot: "gradle", dependabot_ignore: "jaxb",
              dependabot_extra: "npm:/web,npm:/ops/uptime-worker",
              ci: "none", release: "none", package_name: "fake-m"},
             {repo: "FAKE/grp", dependabot: "gradle", dependabot_groups: "skie",
              ci: "none", release: "none", package_name: "fake-grp"},
             {repo: "FAKE/grpbad", dependabot: "gradle", dependabot_groups: "no-such-group",
              ci: "none", release: "none", package_name: "fake-grpbad"},
             {repo: "FAKE/grpnpm", dependabot_groups: "skie",
              ci: "none", release: "none", package_name: "fake-grpnpm"},
             {repo: "FAKE/ma", dependabot: "actions", dependabot_extra: "npm:/web",
              ci: "none", release: "none", package_name: "fake-ma"},
             {repo: "FAKE/mbad", dependabot: "gradle", dependabot_extra: "cargo:/rs",
              ci: "none", release: "none", package_name: "fake-mbad"},
             {repo: "FAKE/mdir", dependabot: "gradle", dependabot_extra: "npm:web",
              ci: "none", release: "none", package_name: "fake-mdir"},
             {repo: "FAKE/mroot", dependabot_ignore: "vitest-major",
              dependabot_extra: "npm:/web,npm:/tools/cli",
              ci: "none", release: "none", package_name: "fake-mroot"},
             {repo: "FAKE/mact", dependabot: "gradle", dependabot_extra: "github-actions:/tools/action",
              ci: "none", release: "none", package_name: "fake-mact"},
             {repo: "FAKE/mdup", dependabot_extra: "npm:/",
              ci: "none", release: "none", package_name: "fake-mdup"},
             {repo: "FAKE/mtwice", dependabot: "gradle", dependabot_extra: "npm:/web,npm:/web",
              ci: "none", release: "none", package_name: "fake-mtwice"},
             {repo: "FAKE/mdots", dependabot: "gradle", dependabot_extra: "npm:/web/../etc",
              ci: "none", release: "none", package_name: "fake-mdots"},
             {repo: "FAKE/meco", dependabot: "gradle", dependabot_extra: "../npm:/web",
              ci: "none", release: "none", package_name: "fake-meco"},
             {repo: "FAKE/mx", dependabot: "gradle", dependabot_ignore: "jaxb",
              dependabot_extra: "npm:/web,npm:/ops/uptime-worker",
              dependabot_extra_ignore: "npm:next-lint-peers",
              ci: "none", release: "none", package_name: "fake-mx"},
             {repo: "FAKE/mxbad", dependabot: "gradle", dependabot_extra: "npm:/web",
              dependabot_extra_ignore: "npm:no-such-fragment",
              ci: "none", release: "none", package_name: "fake-mxbad"},
             {repo: "FAKE/mxfmt", dependabot: "gradle", dependabot_extra: "npm:/web",
              dependabot_extra_ignore: "next-lint-peers",
              ci: "none", release: "none", package_name: "fake-mxfmt"},
             {repo: "FAKE/mxnone", dependabot: "gradle",
              dependabot_extra_ignore: "npm:next-lint-peers",
              ci: "none", release: "none", package_name: "fake-mxnone"},
             {repo: "FAKE/mxtwice", dependabot: "gradle", dependabot_extra: "npm:/web",
              dependabot_extra_ignore: "npm:next-lint-peers,npm:vitest-major",
              ci: "none", release: "none", package_name: "fake-mxtwice"},
             {repo: "FAKE/mxroot", dependabot_extra: "npm:/web",
              dependabot_extra_ignore: "npm:next-lint-peers",
              ci: "none", release: "none", package_name: "fake-mxroot"},
             {repo: "FAKE/sw", dependabot: "swift", ci: "none", release: "none",
              package_name: "fake-sw"},
             {repo: "FAKE/uv", dependabot: "uv", ci: "none", release: "none",
              package_name: "fake-uv"},
             {repo: "FAKE/swi", dependabot: "swift", dependabot_ignore: "vitest-major",
              ci: "none", release: "none", package_name: "fake-swi"},
             {repo: "FAKE/n", dependabot: "none", release_config: "none",
              release_notes: "none"},
             {repo: "FAKE/r", reusable_release: "true", fly_dir: "server",
              package_name: "fake-r"},
             {repo: "FAKE/rs", reusable_release: "true", ci: "none",
              package_name: "fake-rs", skill_path: "skills/one/SKILL.md"},
             {repo: "FAKE/gl", lockfix: "gradle", java_version: "25",
              ci: "none", release: "none", package_name: "fake-gl"},
             {repo: "FAKE/gv", lockfix: "gradle-verify", java_version: "25",
              lockfix_gradle_tasks: "-Pfake.widen :a:build :b:bundleRelease",
              ci: "none", release: "none", package_name: "fake-gv"},
             {repo: "FAKE/gvempty", lockfix: "gradle-verify",
              ci: "none", release: "none", package_name: "fake-gvempty"},
             {repo: "FAKE/gvstray", lockfix: "gradle",
              lockfix_gradle_tasks: ":a:build",
              ci: "none", release: "none", package_name: "fake-gvstray"},
             {repo: "FAKE/gvnone", lockfix_gradle_tasks: ":a:build",
              ci: "none", release: "none", package_name: "fake-gvnone"},
             {repo: "FAKE/fpx", lockfix: "fpx-setup",
              ci: "none", release: "none", package_name: "fake-fpx"},
             {repo: "FAKE/lib", release: "library", ci: "none",
              release_config: "none"},
             {repo: "FAKE/libenv", release: "library", ci: "none",
              release_config: "none", publish_environment: "npm-publish",
              test_command: "npm run typecheck && npm test"},
             {repo: "FAKE/libbad", release: "library", ci: "none",
              release_config: "none", fly_dir: "server"},
             {repo: "FAKE/swc", ci: "swift", release: "none", dependabot: "swift",
              release_config: "none", swift_timeout: "10"},
             {repo: "FAKE/swcfmt", ci: "swift", release: "none", dependabot: "swift",
              release_config: "none", swift_lint_command: "swiftformat . --lint"},
             {repo: "FAKE/swcnolint", ci: "swift", release: "none", dependabot: "swift",
              release_config: "none", swift_lint_command: ""},
             {repo: "FAKE/badci", ci: "gradle", release: "none",
              release_config: "none"},
             {repo: "FAKE/badrel", ci: "none", release: "npm",
              release_config: "none"}]}' \
  "$HERE/fleet.json" > "$ROOT/fleet.json"
ROLLOUT="$ROOT/scripts/rollout.sh"

# --- fake gh ---------------------------------------------------------------
# Serves $GH_FIXTURES/<name> for `gh api repos/*/contents/.github/workflows/<name>`;
# a missing fixture is a 404, and GH_FAIL_MODE forces a non-404 API failure.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'SHIM'
#!/usr/bin/env bash
[ "${1:-}" = "api" ] || { echo "fake gh: unsupported invocation: $*" >&2; exit 1; }
if [ -n "${GH_FAIL_MODE:-}" ]; then
  echo "gh: Internal Server Error (HTTP $GH_FAIL_MODE)" >&2
  exit 1
fi
# `gh api repos/<owner>/<repo>/contents/<path>` -> fixture at <path>.
# Keyed on the full path so a --check that looks in the wrong directory 404s
# here exactly as it would against GitHub, instead of quietly matching a
# same-named file somewhere else.
name="${2#*/contents/}"
if [ -f "$GH_FIXTURES/$name" ]; then
  # Line-wrapped, as the contents API returns it (and as `--jq .content`
  # hands it back) — the decode has to survive embedded newlines.
  base64 < "$GH_FIXTURES/$name" | tr -d '\n' | fold -w 60
  echo
else
  echo "gh: Not Found (HTTP 404)" >&2
  exit 1
fi
SHIM
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

# --- helpers ---------------------------------------------------------------
# Canonical (drift-free) rendering of FAKE/x's stubs, produced by the script
# itself: fixtures that started as the real output make "drift" mean what it
# means in production instead of whatever a hand-written fixture happened to say.
CANON="$TMP/canon"
bash "$ROLLOUT" FAKE/x --render "$CANON" >/dev/null || {
  echo "setup failed: --render did not produce fixtures"; exit 1; }

# The opted-in repo's own canonical stubs. --check RENDERS and then diffs, so
# the ci_dispatch branch of render() is on the drift-detection path too, not
# just --render: a regression there reports every opted-in repo as drifted, or
# worse, stops noticing when one silently loses the escape hatch.
CANON_Y="$TMP/canon-y"
bash "$ROLLOUT" FAKE/y --render "$CANON_Y" >/dev/null || {
  echo "setup failed: --render did not produce FAKE/y fixtures"; exit 1; }

fixtures_y() { # fixtures_y <case> -> fresh copy of FAKE/y's canonical stubs
  local dir="$TMP/casey-$1"
  rm -rf "$dir"; mkdir -p "$dir"
  cp -R "$CANON_Y"/. "$dir"/
  printf '%s' "$dir"
}

fixtures() { # fixtures <case> -> fresh copy of the canonical stubs, echoes dir
  local dir="$TMP/case-$1"
  rm -rf "$dir"; mkdir -p "$dir"
  cp -R "$CANON"/. "$dir"/
  printf '%s' "$dir"
}

run_check() { # run_check <fixture-dir> -> writes $OUT and $ERR, sets $CODE
  # stdout and stderr are captured SEPARATELY on purpose. The report is stdout;
  # stderr is diagnostics. Merging them let a stray diagnostic land in the
  # middle of the report — which is exactly how the EPIPE bug below hid, since
  # every assertion here still matched with a broken-pipe line wedged between a
  # DRIFT header and its diff body.
  OUT="$TMP/out.txt"; ERR="$TMP/err.txt"
  GH_FIXTURES="$1" bash "$ROLLOUT" "${2:-FAKE/x}" --check > "$OUT" 2> "$ERR"
  CODE=$?
}

# --check talks to the network and reports what it found; anything on stderr is
# a bug in the script itself, and it corrupts the body pasted into the drift
# issue. Asserting emptiness is what catches a SIGPIPE/EPIPE regression: the
# stdout assertions alone all passed while the report was being polluted.
assert_clean_stderr() { # assert_clean_stderr <case>
  if [ ! -s "$ERR" ]; then ok "$1: nothing written to stderr"
  else bad "$1: expected clean stderr" "$(sed 's/^/       /' "$ERR")"; fi
}

assert_has() { # assert_has <test> <needle>
  if grep -qF -- "$2" "$OUT"; then ok "$1: reports '$2'"
  else bad "$1: expected '$2'" "got:$(printf '\n')$(sed 's/^/       /' "$OUT")"; fi
}
assert_lacks() {
  if grep -qF -- "$2" "$OUT"; then bad "$1: did not expect '$2'" "got:$(printf '\n')$(sed 's/^/       /' "$OUT")"
  else ok "$1: does not report '$2'"; fi
}
assert_code() {
  if [ "$CODE" = "$2" ]; then ok "$1: exit $2"
  else bad "$1: expected exit $2, got $CODE" "output:$(printf '\n')$(sed 's/^/       /' "$OUT")"; fi
}

# --- A: two drifted stubs are BOTH reported --------------------------------
# The regression this file exists for. `diff` exits 1 by design when files
# differ, so under `set -euo pipefail` the first drifting stub killed the loop
# and every later stub went unexamined — silent under-reporting, not a crash.
DIR=$(fixtures a)
printf '\n# hand-edited: ci\n' >> "$DIR/.github/workflows/ci.yml"
printf '\n# hand-edited: release-please\n' >> "$DIR/.github/workflows/release-please.yml"
run_check "$DIR"
assert_has  A "DRIFT    FAKE/x/.github/workflows/ci.yml"
assert_has  A "DRIFT    FAKE/x/.github/workflows/release-please.yml"
# The headers are not the report — the per-stub diff body IS the payload that
# fleet-drift.yml pastes into the issue. Assert it survives, or a change that
# stops printing it ships green through the CI step this suite backs.
assert_has  A "# hand-edited: ci"
assert_code A 1
assert_clean_stderr A

# --- B: drift does not hide a MISSING stub later in the set ----------------
DIR=$(fixtures b)
printf '\n# hand-edited: ci\n' >> "$DIR/.github/workflows/ci.yml"
rm "$DIR/.github/workflows/claude.yml"
run_check "$DIR"
assert_has  B "DRIFT    FAKE/x/.github/workflows/ci.yml"
assert_has  B "MISSING  FAKE/x/.github/workflows/claude.yml"
assert_code B 1

# --- C: clean repo is OK ---------------------------------------------------
DIR=$(fixtures c)
run_check "$DIR"
assert_has   C "OK       FAKE/x"
assert_lacks C "DRIFT"
assert_code  C 0

# --- D: a non-404 API failure is "unknown" (exit 2), not "missing" ---------
DIR=$(fixtures d)
OUT="$TMP/out.txt"; ERR="$TMP/err.txt"
GH_FIXTURES="$DIR" GH_FAIL_MODE=500 bash "$ROLLOUT" FAKE/x --check > "$OUT" 2> "$ERR"
CODE=$?
assert_has   D "ERROR    FAKE/x/"
assert_lacks D "MISSING"
assert_code  D 2
# The stub's 500 goes to rollout.sh's own gh.err buffer and comes back on
# stdout as `ERROR`; an API failure is reported, never leaked raw.
assert_clean_stderr D

# --- E: a diff LONGER than the pipe buffer still reports every later stub ----
# Case A covers the `diff` half of rollout.sh's `|| true`: diff exits 1 on any
# difference, so a 2-line edit is enough to catch a regression that drops it.
# It cannot catch the OTHER half — a reader that stops early while something
# upstream is still writing, which costs either the rest of the loop or the
# integrity of the report.
#
# rollout.sh now has no such reader: the comparison is a string test rather
# than `diff -q`, and the 20-line cap is `sed -n '1,20p'` (consumes the stream)
# rather than `| head -20` (exits at 20). This case is the regression test for
# both, and it needs a diff big enough to outlast a pipe buffer before any of
# it bites — not merely longer than the 20-line cap. macOS sizes that buffer up
# to 64KB, so a "21 line" fixture proves nothing. The 5000 lines below are
# 160KB of filler, ~190KB once diff framing and the 4-space prefix are added.
# Do not "simplify" them down.
#
# Note this has only ever FAILED on a CI runner, and did not reproduce locally
# across bash 3.2/5.3, BSD and GNU diff, or inputs up to 200k lines — it is a
# race on whether the reader exits before the writer finishes. A green local
# run therefore does not clear this case; the stderr assertion below is what
# reports it honestly if it ever comes back.
# (Note also the braces must enclose the `|| true`: `{ diff ...; } || true |
# sed ...` parses as `{ diff ...; } || (true | sed ...)` and is a different bug.)
#
# ci.yml is early in the stub glob and release-please.yml is last, so the
# assertion that BOTH are reported is what fails if the loop dies early.
DIR=$(fixtures e)
awk 'BEGIN{for(i=1;i<=5000;i++) printf "# hand-edited filler line %05d\n", i}' >> "$DIR/.github/workflows/ci.yml"
printf '\n# hand-edited: release-please\n' >> "$DIR/.github/workflows/release-please.yml"
run_check "$DIR"
assert_has  E "DRIFT    FAKE/x/.github/workflows/ci.yml"
assert_has  E "DRIFT    FAKE/x/.github/workflows/release-please.yml"
assert_code E 1
# ...and the cap itself still holds: the indented diff body printed under
# ci.yml's header is exactly 20 lines, not 5000 pasted into a GitHub issue.
BODY=$(awk '/^DRIFT    FAKE\/x\/\.github\/workflows\/ci\.yml$/{f=1;next} f&&/^    /{c++;next} f{exit} END{print c+0}' "$OUT")
if [ "$BODY" = 20 ]; then ok "E: ci.yml diff body capped at 20 lines"
else bad "E: expected a 20-line diff body for ci.yml, got $BODY" "head of output:$(printf '\n')$(head -5 "$OUT" | sed 's/^/       /')"; fi
# The assertion that actually catches EPIPE: a 190KB diff must not make the
# script say anything on stderr. This is the row that was red on CI.
assert_clean_stderr E

# --- F: the PR body carries --reason, and stays honest without it ----------
# The body is the ONLY thing a consumer repo's auto-review sees explaining why
# a stub changed. When the motive lives in chrischall/workflows, a body saying
# just "regenerated from fleet.json" reads as an unexplained removal — and the
# reviewer refuses, correctly (tock-mcp#73, failed twice on exactly that).
#
# This failure mode is silent: a PR that under-explains itself is structurally
# indistinguishable from one that doesn't, and no check downstream looks. So
# `--pr-body` renders the body with no network and no clone, and these pin it.
run_body() { # run_body <args...> -> writes $OUT, sets $CODE
  OUT="$TMP/body.txt"; ERR="$TMP/body-err.txt"
  bash "$ROLLOUT" FAKE/x --pr-body "$@" > "$OUT" 2> "$ERR"
  CODE=$?
}

run_body --only release-please --reason "The pin dodged a hard error #56 removed."
assert_code  F1 0
assert_has   F1 "## Why this change"
assert_has   F1 "The pin dodged a hard error #56 removed."
assert_has   F1 "Single-stub sync"
assert_clean_stderr F1

# No --reason: no empty heading. A "## Why this change" with nothing under it
# is worse than none — it reads as a section someone forgot to fill in.
run_body --only release-please
assert_code  F2 0
assert_lacks F2 "## Why this change"
assert_has   F2 "Single-stub sync"

# Full conversion body keeps its stub inventory AND takes a reason.
run_body --reason "Fleet-wide template correction."
assert_code  F3 0
assert_has   F3 "## Why this change"
assert_has   F3 "Fleet-wide template correction."
assert_has   F3 "- pr-auto-review: reusable"
assert_has   F3 "After this PR is open, run"
# fleet-audit#1353: the body is what the consumer's reviewer reads, and it
# used to say "pass-only arming" while the pipeline arms same-repo PRs on pass
# OR warn and holds only forks to pass (#336). Pin the true statement.
assert_lacks F3 "pass-only arming"
assert_has   F3 "pass/warn arming (forks: pass only)"

# --- S: sanitize_release_message, and the sed range that removes it --------
# The dependabot squash-body fix (#266) is opt-in per repo. Both directions
# need pinning, and the OFF one is the dangerous half: `auto-merge.yml` has no
# other `with:` input, so the render deletes the whole block by sed RANGE. An
# unterminated range runs to end of file, and what follows here is the
# `secrets:` block that arms the merge — get it wrong and 80 repos stop
# merging anything, on the path nobody watches until it is quiet.
S_OFF="$TMP/s-off"; bash "$ROLLOUT" FAKE/x --render "$S_OFF" >/dev/null
S_OFF_FILE="$S_OFF/.github/workflows/auto-merge.yml"
if grep -q 'sanitize_release_message' "$S_OFF_FILE"; then
  bad "S: unset" "auto-merge.yml carries the input without opting in"
else ok "S: unset drops the input"; fi
if grep -q '^    with:$' "$S_OFF_FILE"; then
  bad "S: unset" "a bare 'with:' was left behind — GitHub refuses an empty mapping"
else ok "S: unset drops the whole with: block, not just the value line"; fi
# THE RANGE MUST NOT OVERRUN. This is the assertion the others are decoration
# for: everything after the deleted block has to survive.
if grep -q '^    secrets:$' "$S_OFF_FILE" && grep -q 'release_pat:' "$S_OFF_FILE"; then
  ok "S: unset leaves the secrets block intact"
else bad "S: unset" "the sed range ate the secrets block:$(printf '\n')$(cat "$S_OFF_FILE")"; fi
# And the comment goes with the line it explains, the way ci_dispatch's does.
if grep -q 'Empty renders as false' "$S_OFF_FILE"; then
  bad "S: unset" "the rationale comment was left behind without its input"
else ok "S: unset drops the rationale comment too"; fi

S_ON="$TMP/s-on"; bash "$ROLLOUT" FAKE/s --render "$S_ON" >/dev/null
S_ON_FILE="$S_ON/.github/workflows/auto-merge.yml"
if grep -q '^      sanitize_release_message: true$' "$S_ON_FILE"; then
  ok "S: sanitize_release_message=true renders the input"
else bad "S: opted in" "the input is missing:$(printf '\n')$(cat "$S_ON_FILE")"; fi
if grep -q '^    with:$' "$S_ON_FILE" && grep -q '^    secrets:$' "$S_ON_FILE"; then
  ok "S: opted in keeps both with: and secrets:"
else bad "S: opted in" "with:/secrets: not both present:$(printf '\n')$(cat "$S_ON_FILE")"; fi
# An empty value is NOT the same as `false` to a typed boolean input, which is
# why the line is deleted rather than rendered blank. Nothing else may render
# it blank either.
if grep -qE '^      sanitize_release_message:[[:space:]]*$' "$S_ON_FILE" "$S_OFF_FILE"; then
  bad "S" "a bare 'sanitize_release_message:' rendered — that passes an explicit null"
else ok "S: neither render leaves a bare key passing null"; fi

# --- AM: auto_merge_event picks the stub's trigger -------------------------
# GitHub blocks `pull_request_target` on public repos by default from
# 2026-12-02: every auto-merge run there became a `startup_failure` and no PR
# armed. Public repos (the default) render `pull_request`; a private repo opts
# into `pull_request_target`. Anything else must refuse to render rather than
# ship a stub that never runs.
E_FILE="$S_OFF/.github/workflows/auto-merge.yml"
if grep -q '^  pull_request:$' "$E_FILE" && ! grep -q 'pull_request_target:' "$E_FILE"; then
  ok "AM: the default renders pull_request"
else bad "AM: default" "expected an 'on: pull_request:' trigger:$(printf '\n')$(cat "$E_FILE")"; fi
if grep -q '__AUTO_MERGE_EVENT__' "$E_FILE"; then
  bad "AM: default" "the placeholder survived the render"
else ok "AM: no placeholder left behind"; fi
E_T="$TMP/e-t"; bash "$ROLLOUT" FAKE/t --render "$E_T" >/dev/null
if grep -q '^  pull_request_target:$' "$E_T/.github/workflows/auto-merge.yml"; then
  ok "AM: auto_merge_event=pull_request_target renders it"
else bad "AM: opted in" "expected pull_request_target:$(printf '\n')$(cat "$E_T/.github/workflows/auto-merge.yml")"; fi
if bash "$ROLLOUT" FAKE/badevent --render "$TMP/e-bad" >/dev/null 2>&1; then
  bad "AM: invalid" "auto_merge_event=push rendered instead of refusing"
else ok "AM: an unknown auto_merge_event refuses to render"; fi

# --- G: ci_dispatch renders the manual trigger, and only when opted in -----
G="$TMP/g-off"; bash "$ROLLOUT" FAKE/x --render "$G" >/dev/null
if grep -q '^  workflow_dispatch:$' "$G/.github/workflows/ci.yml"; then
  bad "G: unset ci_dispatch" "ci.yml gained workflow_dispatch without opting in"
else ok "G: unset ci_dispatch leaves ci.yml without workflow_dispatch"; fi
# The rationale comment must go with it — a stranded comment explaining a
# trigger that is not there is how the skill-path block drifted (issue #138).
if grep -q 'A manual gate, for when the automatic one' "$G/.github/workflows/ci.yml"; then
  bad "G: unset ci_dispatch" "the rationale comment was left behind without its trigger"
else ok "G: unset ci_dispatch drops the rationale comment too"; fi

G2="$TMP/g-on"; bash "$ROLLOUT" FAKE/y --render "$G2" >/dev/null
if grep -q '^  workflow_dispatch:$' "$G2/.github/workflows/ci.yml"; then
  ok "G: ci_dispatch=true renders workflow_dispatch"
else bad "G: ci_dispatch=true" "ci.yml has no workflow_dispatch:$(printf '\n')$(sed -n '10,20p' "$G2/.github/workflows/ci.yml")"; fi
# It has to sit under `on:`, not merely appear somewhere in the file.
if ruby -ryaml -e 'y=YAML.load_file(ARGV[0]); exit(y[true].key?("workflow_dispatch") ? 0 : 1)' "$G2/.github/workflows/ci.yml" 2>/dev/null; then
  ok "G: workflow_dispatch parses as a trigger under on:"
else bad "G: ci_dispatch=true" "workflow_dispatch is not a key under on:"; fi

# --- H: --check over an opted-in repo, both directions ---------------------
# CLAUDE.md: any change to what --check compares needs a case here, because its
# failure mode is a report that quietly says less than it should.
DIR=$(fixtures_y h1)
run_check "$DIR" FAKE/y
assert_has  H1 "OK       FAKE/y"
assert_code H1 0
assert_clean_stderr H1

# A repo that lost its dispatch trigger must be REPORTED, not shrugged off —
# that is the whole point of recording the opt-in in fleet.json rather than
# leaving it a hand-edit the next --execute deletes (issue #76).
DIR=$(fixtures_y h2)
grep -v '^  workflow_dispatch:$' "$DIR/.github/workflows/ci.yml" > "$DIR/.github/workflows/ci.yml.tmp" && mv "$DIR/.github/workflows/ci.yml.tmp" "$DIR/.github/workflows/ci.yml"
run_check "$DIR" FAKE/y
assert_has  H2 "DRIFT    FAKE/y/.github/workflows/ci.yml"
assert_code H2 1

# --- I: ci-fork-status renders with standard CI, and never without it ------
# Sequenced after H so the file keeps its A-H-I lettering; it was first added
# between G and H, which read as a renumbering rather than an addition.
# CLAUDE.md: a new stub needs a case here. This one has a sharper failure than
# most — the workflow triggers on the "CI" workflow BY NAME, so rendering it
# where ci.yml is absent produces a workflow that can never fire and silently
# never posts `ci-gated` for a fork.
I="$TMP/i-std"; bash "$ROLLOUT" FAKE/x --render "$I" >/dev/null
if [ -f "$I/.github/workflows/ci-fork-status.yml" ]; then
  ok "I: standard CI mode renders ci-fork-status.yml"
else bad "I: standard CI" "ci-fork-status.yml was not rendered alongside ci.yml"; fi

# It must trigger on the CI workflow's NAME, and only for completed runs.
if ruby -ryaml -e '
  y = YAML.load_file(ARGV[0])
  wr = y[true]["workflow_run"]
  exit(wr["workflows"] == ["CI"] && wr["types"] == ["completed"] ? 0 : 1)' "$I/.github/workflows/ci-fork-status.yml" 2>/dev/null; then
  ok "I: triggers on workflow_run of \"CI\", completed only"
else bad "I: trigger shape" "workflow_run does not name the CI workflow on completion"; fi

# The pwn-request guard: it must never check out head-repo content.
# Match a USES line, not the security comment that warns against it — a bare
# grep for the string matches that comment and fails on a correct file.
if grep -qE "^[[:space:]]*-?[[:space:]]*uses:[[:space:]]*actions/checkout" "$I/.github/workflows/ci-fork-status.yml"; then
  bad "I: security" "ci-fork-status.yml checks out code — it runs with a WRITE token on untrusted forks"
else ok "I: ci-fork-status.yml checks out nothing (pwn-request guard)"; fi

# And it must only act on forks; a same-repo PR posts its own status.
if grep -q "head_repository.full_name != github.repository" "$I/.github/workflows/ci-fork-status.yml"; then
  ok "I: guarded to fork PRs only"
else bad "I: fork guard" "missing the head_repository != repository condition"; fi

# The "never without it" half needs a repo whose ci mode is NOT standard —
# there was no such fixture, so that claim was asserted by the case NAME and
# tested by nothing. FAKE/z has `ci: "none"`.
IZ="$TMP/i-none"; bash "$ROLLOUT" FAKE/z --render "$IZ" >/dev/null
if [ -f "$IZ/.github/workflows/ci-fork-status.yml" ]; then
  bad "I: non-standard ci" "ci-fork-status.yml rendered without ci.yml — it triggers on the \"CI\" workflow by NAME, so it could never fire"
else ok "I: non-standard ci mode renders no ci-fork-status.yml"; fi
if [ -f "$IZ/.github/workflows/ci.yml" ]; then
  bad "I: non-standard ci" "ci.yml rendered for a repo with ci mode 'none'"
else ok "I: non-standard ci mode renders no ci.yml either"; fi

# --- J: the PR-creation path's labelling invariants ------------------------
# Static assertions, not behavioural: the suite never runs --execute (it would
# push branches and open PRs), so the label step cannot be exercised. These pin
# the two properties whose failure would be worst.
#
# The first is the serious one. rollout.sh opens PRs across the whole fleet in
# one sweep; if it ever applied an ARMING label, sixty PRs would auto-merge
# without a human or a review having seen them.
if grep -nE "add-label[[:space:]]+(ready-to-merge|release-ready)" "$ROLLOUT" >/dev/null; then
  bad "J: arming" "rollout.sh applies an ARMING label — a fleet sweep would auto-merge every PR it opens"
else ok "J: rollout.sh never applies an arming label"; fi

# Second: the label is best-effort. The sync is already pushed and the PR
# already open by then, so a labelling hiccup must not read as a failed
# rollout — the branch would look unsynced when it is not.
if grep -A2 'gh pr edit "$PR_URL"' "$ROLLOUT" | grep -q "2>/dev/null\|>/dev/null 2>&1"; then
  ok "J: the label step is best-effort (failure does not abort the rollout)"
else bad "J: best-effort" "the label step can abort a rollout that already pushed and opened its PR"; fi

# And it must be guarded on the label existing: a repo with no `ci` label has no
# such convention to satisfy, and erroring there would fail rollouts that are
# entirely correct.
if grep -q 'gh label list --repo "$REPO"' "$ROLLOUT"; then
  ok "J: label applied only where the repo has one"
else bad "J: guard" "the label is applied unconditionally"; fi


# --- K: stubs render to their REPO-RELATIVE paths, not a flat directory -----
# The whole point of the destination-path change: templates that do not live in
# .github/workflows/ (dependabot.yml, release-please-config.json,
# .github/release.yml) have to land where the consumer repo actually keeps
# them. A flat stage silently put every one of them in .github/workflows/,
# where dependabot and release-please would never look — a no-op rollout that
# reports success.
DIR="$TMP/paths"
bash "$ROLLOUT" FAKE/x --render "$DIR" >/dev/null 2>&1
for want in .github/workflows/ci.yml \
            .github/workflows/pr-auto-review.yml \
            .github/dependabot.yml \
            .github/release.yml \
            release-please-config.json; do
  if [ -f "$DIR/$want" ]; then ok "K: renders $want"
  else bad "K: $want" "not rendered; got:$(printf '\n')$(cd "$DIR" && find . -type f | sed 's|^\./|       |')"; fi
done

# --- L: the rendered config files are VALID, not merely present ------------
# A JSON template rendered through sed can lose its syntax to a value
# containing a quote or a backslash and still be written out happily; the
# failure then surfaces as release-please skipping the repo entirely.
if ruby -rjson -e 'JSON.parse(File.read(ARGV[0]))' "$DIR/release-please-config.json" 2>/dev/null; then
  ok "L: release-please-config.json is valid JSON"
else bad "L: JSON" "rendered release-please-config.json does not parse"; fi

if ruby -ryaml -e 'YAML.safe_load(File.read(ARGV[0]))' "$DIR/.github/dependabot.yml" 2>/dev/null; then
  ok "L: dependabot.yml is valid YAML"
else bad "L: YAML" "rendered dependabot.yml does not parse"; fi

# The reason this whole change exists: @vitest/coverage-v8 must be pinned into
# the vitest group by EXACT name. Dependabot scores group patterns by
# specificity and hands the dependency to the highest scorer, so the wildcard
# "@vitest/*" (94) loses it to the pattern-less dev-dependencies group (500);
# the exact name scores 1000 and wins. Without this line the fleet goes back to
# two peer-conflicting PRs per vitest major that deadlock on ERESOLVE.
if grep -q '"@vitest/coverage-v8"' "$DIR/.github/dependabot.yml"; then
  ok "L: dependabot.yml pins @vitest/coverage-v8 by exact name"
else bad "L: vitest pin" "the vitest group does not list @vitest/coverage-v8 exactly"; fi

# release-please-config.json carries the RELEASE POLICY — which commit types
# bump and which stay hidden. It drifted into 78 unique copies, 8 of them with
# no changelog-sections at all, which is why it is templated now.
if ruby -rjson -e '
  c = JSON.parse(File.read(ARGV[0]))["packages"]["."]
  s = c["changelog-sections"].map { |x| x["type"] }
  hidden = c["changelog-sections"].select { |x| x["hidden"] }.map { |x| x["type"] }
  abort "missing types" unless (%w[feat fix perf ci chore test build] - s).empty?
  abort "ci/chore/test/build must be hidden" unless (%w[ci chore test build] - hidden).empty?
  abort "feat/fix must NOT be hidden" unless (%w[feat fix] & hidden).empty?
' "$DIR/release-please-config.json" 2>/dev/null; then
  ok "L: changelog-sections encode the fleet release policy"
else bad "L: policy" "rendered changelog-sections do not match the fleet release policy"; fi

# --- M: --only narrows to a stub OUTSIDE .github/workflows ------------------
# --only is how a single-template change reaches the fleet without regenerating
# everything (issue #76). It matched on a flat filename, so it could not name a
# file in another directory at all.
DIR="$TMP/only-dependabot"
bash "$ROLLOUT" FAKE/x --render "$DIR" --only dependabot >/dev/null 2>&1
if [ -f "$DIR/.github/dependabot.yml" ] && [ ! -f "$DIR/.github/workflows/ci.yml" ]; then
  ok "M: --only dependabot renders just .github/dependabot.yml"
else bad "M: --only" "expected only .github/dependabot.yml; got:$(printf '\n')$(cd "$DIR" && find . -type f | sed 's|^\./|       |')"; fi

DIR="$TMP/only-rpc"
bash "$ROLLOUT" FAKE/x --render "$DIR" --only release-please-config >/dev/null 2>&1
if [ -f "$DIR/release-please-config.json" ] && [ ! -f "$DIR/.github/workflows/release-please.yml" ]; then
  ok "M: --only release-please-config does not collide with the release-please workflow"
else bad "M: collision" "--only release-please-config did not select the config file alone"; fi

# The reverse direction of the same collision: the workflow stub and the config
# file share a name prefix, and `--only release-please` must still mean the
# workflow.
DIR="$TMP/only-rp"
bash "$ROLLOUT" FAKE/x --render "$DIR" --only release-please >/dev/null 2>&1
if [ -f "$DIR/.github/workflows/release-please.yml" ] && [ ! -f "$DIR/release-please-config.json" ]; then
  ok "M: --only release-please still means the workflow stub"
else bad "M: prefix" "--only release-please selected the wrong file(s)"; fi

# --- N: per-repo ecosystem selection ---------------------------------------
# A gradle repo must not be handed an npm dependabot config: it would open PRs
# against a package.json that does not exist, while its real dependencies go
# unwatched. FAKE/g is gradle, FAKE/z (ci: none) keeps the actions-only variant.
DIR="$TMP/gradle"
bash "$ROLLOUT" FAKE/g --render "$DIR" >/dev/null 2>&1
if grep -q "package-ecosystem: gradle" "$DIR/.github/dependabot.yml" 2>/dev/null &&
   ! grep -q "package-ecosystem: npm" "$DIR/.github/dependabot.yml" 2>/dev/null; then
  ok "N: a gradle repo renders the gradle ecosystem, not npm"
else bad "N: gradle" "gradle repo did not get the gradle dependabot config"; fi

# github-actions updates are wanted in EVERY repo, whatever the language —
# that block is the one thing all three variants share.
for v in npm gradle; do
  if grep -q "package-ecosystem: github-actions" "$TMP/${v/npm/paths}/.github/dependabot.yml" 2>/dev/null ||
     grep -q "package-ecosystem: github-actions" "$TMP/$v/.github/dependabot.yml" 2>/dev/null; then
    ok "N: $v variant still watches github-actions"
  else bad "N: $v actions" "the $v dependabot variant dropped the github-actions ecosystem"; fi
done

# --- O: opting out renders nothing rather than an empty file ---------------
# A repo with no npm/gradle manifest (or one deliberately excluded) must not
# receive a stub file at all — an empty or half-rendered dependabot.yml is a
# config error GitHub reports on the repo, not a no-op.
DIR="$TMP/optout"
bash "$ROLLOUT" FAKE/n --render "$DIR" >/dev/null 2>&1
if [ ! -e "$DIR/.github/dependabot.yml" ]; then ok "O: dependabot: none renders no file"
else bad "O: opt-out" "rendered a dependabot.yml for a repo that opted out"; fi
if [ ! -e "$DIR/release-please-config.json" ]; then ok "O: release_config: none renders no file"
else bad "O: opt-out" "rendered a release-please-config.json for a repo that opted out"; fi

# --- P: --check reports and fetches REPO-RELATIVE paths --------------------
# The report is what fleet-drift.yml pastes into the drift issue. With files in
# three directories a bare basename no longer identifies anything, and — worse
# — a --check that asks for .github/workflows/dependabot.yml gets a 404 and
# reports every repo in the fleet as MISSING a file it correctly does not have.
DIR=$(fixtures p)
printf '\n# hand-edited\n' >> "$DIR/.github/dependabot.yml"
run_check "$DIR"
assert_has  P "DRIFT    FAKE/x/.github/dependabot.yml"
assert_code P 1
assert_clean_stderr P

DIR=$(fixtures q)
rm "$DIR/release-please-config.json"
run_check "$DIR"
assert_has  P "MISSING  FAKE/x/release-please-config.json"
assert_code P 1

DIR=$(fixtures r)
run_check "$DIR"
assert_has   P "OK       FAKE/x"
assert_lacks P "MISSING"
assert_code  P 0


# --- Q: every --only a template recommends must actually resolve ------------
# The gap that let a broken instruction through review. --only names the
# DESTINATION basename, so templates/release-notes.yml -> .github/release.yml
# is `--only release`; the template's own header said `--only release-notes`,
# which exits 1. Nothing caught it because block M only exercised the two
# stubs whose template name happens to match their destination.
#
# Asserting the whole class rather than the one case: a template header is
# copied into every consumer repo, so a wrong command there is cheap to fix
# now and costs a second full fleet rollout once it has shipped to 81 repos.
# ci-gradle.yml is a starter template nothing renders, so it is exempt.
# Resolving is necessary but not sufficient: a header reading `--only claude`
# inside dependabot-npm.yml resolves perfectly and regenerates the WRONG file.
# So each template DECLARES its destination ("# Renders to: <path>") and this
# asserts the recommended name produces exactly that path — the two halves of
# the header have to agree with rollout.sh, and with each other.
#
# Content cannot be the fingerprint here: the three dependabot variants render
# to the same destination and share a byte-identical header, so a header match
# would pass whichever one happened to render.
#
# ci-gradle.yml is a starter template nothing renders, so it is exempt.
while IFS= read -r t; do
  tname=$(basename "$t")
  name=$(grep -oE -- '--only [a-z0-9-]+' "$t" | head -1 | awk '{print $2}')
  want=$(sed -n 's/^# Renders to: //p' "$t" | head -1)
  [ -n "$name" ] || continue
  if [ -z "$want" ]; then
    bad "Q: $tname" "recommends \`--only $name\` but declares no '# Renders to:' line, so nothing can check the two agree"
    continue
  fi
  # Render with a repo whose fleet.json config selects THIS template.
  case "$tname" in
    dependabot-gradle.yml)  repo=FAKE/g ;;
    dependabot-actions.yml) repo=FAKE/a ;;
    dependabot-swift.yml)   repo=FAKE/sw ;;
    dependabot-uv.yml)      repo=FAKE/uv ;;
    *)                      repo=FAKE/x ;;
  esac
  rm -rf "$TMP/only-q"
  if ! bash "$ROLLOUT" "$repo" --render "$TMP/only-q" --only "$name" >/dev/null 2>&1; then
    bad "Q: $tname" "its header recommends \`--only $name\`, which exits 1 — and that comment renders into every consumer repo"
    continue
  fi
  got=$(cd "$TMP/only-q" && find . -type f | sed 's|^\./||')
  if [ "$got" = "$want" ]; then
    ok "Q: $tname — --only $name renders $want"
  else
    bad "Q: $tname" "declares it renders $want, but \`--only $name\` produced $(printf '%s' "$got" | tr '\n' ' ') — the header would send an operator at the wrong file"
  fi
done < <(grep -lE -- '--only [a-z0-9-]+' "$HERE"/templates/*.yml "$HERE"/templates/*.json 2>/dev/null | grep -v ci-gradle)

# --- R: --only accepts a stub named WITH its extension ----------------------
# `--only ci.yml` worked because .yml was stripped; `--only
# release-please-config.json` did not, because only `.yml` was. Stub extensions
# vary now, so the strip has to be extension-agnostic.
for spelling in release-please-config release-please-config.json; do
  if bash "$ROLLOUT" FAKE/x --render "$TMP/only-r" --only "$spelling" >/dev/null 2>&1 &&
     [ -f "$TMP/only-r/release-please-config.json" ]; then
    ok "R: --only $spelling resolves"
  else bad "R: --only $spelling" "did not resolve to release-please-config.json"; fi
  rm -rf "$TMP/only-r"
done

# --- S: the single-stub commit body names the file it actually regenerated --
# It hardcoded templates/$ONLY.yml, which for the new stubs names templates
# that do not exist (templates/dependabot.yml, templates/release.yml). The
# commit message is the only record of what a sync touched.
if grep -q 'Regenerated \$ONLY_PATH from fleet.json' "$ROLLOUT"; then
  ok "S: single-stub commit body uses the resolved stub path"
else bad "S: commit body" "still names templates/\$ONLY.yml, which does not exist for stubs whose template and destination differ"; fi


# --- T: a repo-specific `ignore:` block survives templating -----------------
# gogcli-mcp and curtaincall were opted out of the dependabot template
# entirely, purely to protect one hand-written `ignore:` block each — which
# also cost them the vitest pin and every future fix. The block is a fragment
# now, so the config is templated AND the hold is kept. If this regresses, the
# hold disappears silently: dependabot simply starts proposing bumps that
# cannot install (mcp-host's vitest ceiling) or that break the
# build (curtaincall's javax-namespace JAXB pin).
DIR="$TMP/ign-on"
bash "$ROLLOUT" FAKE/i --render "$DIR" --only dependabot >/dev/null 2>&1
if ruby -ryaml -e '
    d = YAML.safe_load(File.read(ARGV[0]))
    ign = (d["updates"] || []).flat_map { |u| u["ignore"] || [] }
    abort "no ignore entries" if ign.empty?
    abort "wrong dep" unless ign.any? { |i| i["dependency-name"] == "vitest" }
  ' "$DIR/.github/dependabot.yml" 2>/dev/null; then
  ok "T: dependabot_ignore splices the fragment into the rendered config"
else
  bad "T: fragment" "the ignore block did not survive rendering — the hold it protects is silently gone"
fi

# The comment marker must never survive into a consumer repo, spliced or not.
for case in ign-on paths; do
  if grep -q '__DEPENDABOT_IGNORE__' "$TMP/$case/.github/dependabot.yml" 2>/dev/null; then
    bad "T: marker ($case)" "the __DEPENDABOT_IGNORE__ marker rendered literally into the output"
  else
    ok "T: marker removed ($case)"
  fi
done

# And a repo with no fragment gets no `ignore:` key at all — an empty one is a
# config error GitHub reports on the repo.
if ruby -ryaml -e '
    d = YAML.safe_load(File.read(ARGV[0]))
    abort "ignore present" if (d["updates"] || []).any? { |u| u.key?("ignore") }
  ' "$TMP/paths/.github/dependabot.yml" 2>/dev/null; then
  ok "T: no fragment renders no ignore: key"
else
  bad "T: empty ignore" "a repo without dependabot_ignore rendered an ignore: key anyway"
fi

# --- U: a fragment name with no file is a hard error, not a silent drop -----
# Failing loudly matters more than usual here: the quiet failure is a rendered
# config that looks right and has simply lost the hold.
OUT="$TMP/badfrag.txt"
if bash "$ROLLOUT" FAKE/bad --render "$TMP/badfrag" --only dependabot >"$OUT" 2>&1; then
  bad "U: bad fragment" "an unknown dependabot_ignore name rendered successfully instead of failing"
else
  if grep -q "has no fragment" "$OUT"; then
    ok "U: an unknown dependabot_ignore name fails with a named error"
  else
    bad "U: bad fragment" "failed, but without naming the missing fragment: $(head -1 "$OUT")"
  fi
fi

# --- V: every shipped fragment is valid in the position it is spliced into --
# A fragment is indented YAML with no document of its own, so nothing else
# parses it until it is already inside 80 repos.
for f in "$HERE"/templates/fragments/dependabot-ignore-*.yml; do
  fname=$(basename "$f")
  if { echo "updates:"; echo "  - package-ecosystem: npm"; cat "$f"; } |
     ruby -ryaml -e 'd=YAML.safe_load(STDIN.read); abort "no entries" if (d["updates"][0]["ignore"]||[]).empty?' 2>/dev/null; then
    ok "V: $fname parses as an ignore block at its splice indentation"
  else
    bad "V: $fname" "does not parse as an ignore: block when spliced into an update entry"
  fi
done


# --- W: optional release-please keys — empty means ABSENT, not defaulted ----
# The regression this whole PR exists to prevent, and it had no test.
#
# `bump-minor-pre-major` is a per-repo choice. A template that does not carry
# the key drops it from every repo that set it, and the next breaking change
# there bumps 0.x straight to 1.0.0 instead of the minor — a major nobody
# chose, once per repo (encore-ios #39). The same shape applies to
# include-*-in-tag: three repos leave them unset and two of those tag as
# <name>-v<version>, and release-please finds the previous release BY TAG.
#
# So the assertion is not "the value round-trips" but "an unset key is ABSENT
# from the rendered JSON". A defaulted key and a missing key are the same
# character count in a diff and completely different releases.
DIR="$TMP/rp-keys"
bash "$ROLLOUT" FAKE/p --render "$DIR" --only release-please-config >/dev/null 2>&1
if ruby -rjson -e '
    p = JSON.parse(File.read(ARGV[0]))["packages"]["."]
    abort "bump-minor-pre-major missing"    unless p["bump-minor-pre-major"] == true
    abort "bump-minor-pre-major not a bool" unless p["bump-minor-pre-major"].is_a?(TrueClass)
    abort "initial-version wrong"           unless p["initial-version"] == "0.1.0"
    abort "include-v-in-tag PRESENT"         if p.key?("include-v-in-tag")
    abort "include-component-in-tag PRESENT" if p.key?("include-component-in-tag")
  ' "$DIR/release-please-config.json" 2>"$TMP/w.err"; then
  ok "W: set keys render (as JSON booleans/strings) and unset keys are absent"
else
  bad "W: optional keys" "$(cat "$TMP/w.err")"
fi

# The mirror image: FAKE/x takes the fleet defaults, so it must NOT gain the
# two keys it never had, and MUST carry the two it does.
DIR="$TMP/rp-default"
bash "$ROLLOUT" FAKE/x --render "$DIR" --only release-please-config >/dev/null 2>&1
if ruby -rjson -e '
    p = JSON.parse(File.read(ARGV[0]))["packages"]["."]
    abort "bump-minor-pre-major invented" if p.key?("bump-minor-pre-major")
    abort "initial-version invented"      if p.key?("initial-version")
    abort "include-v-in-tag wrong"         unless p["include-v-in-tag"] == true
    abort "include-component-in-tag wrong" unless p["include-component-in-tag"] == false
  ' "$DIR/release-please-config.json" 2>"$TMP/w2.err"; then
  ok "W: a repo on the defaults neither gains nor loses optional keys"
else
  bad "W: defaults" "$(cat "$TMP/w2.err")"
fi

# `false` must survive as false rather than being treated as "unset" — the
# jq overlay tests the STRING for emptiness, and a truthiness test there would
# silently delete every explicitly-false key.
if ruby -rjson -e '
    p = JSON.parse(File.read(ARGV[0]))["packages"]["."]
    abort "explicit false was dropped" unless p["include-component-in-tag"] == false
  ' "$TMP/rp-default/release-please-config.json" 2>/dev/null; then
  ok "W: an explicit false is kept, not treated as unset"
else
  bad "W: false" "include-component-in-tag: false was dropped — a truthiness test where an emptiness test belongs"
fi

# version_files still land alongside the shared object entries, and the
# optional-key overlay must not have clobbered them.
if ruby -rjson -e '
    e = JSON.parse(File.read(ARGV[0]))["packages"]["."]["extra-files"]
    abort "version file missing" unless e.include?("src/version.ts")
    abort "shared entries lost"  unless e.count { |x| x.is_a?(Hash) } == 6
  ' "$TMP/rp-default/release-please-config.json" 2>/dev/null; then
  ok "W: version_files append without disturbing the shared extra-files"
else
  bad "W: extra-files" "the optional-key overlay disturbed extra-files"
fi


# --- X: --only takes a LIST, so one repo needs one PR ----------------------
# Three repo-config stubs landed together. Syncing them one at a time is three
# PRs per repo — 213 across the fleet instead of 75, each with its own review,
# CI run and auto-merge. It is also worse for correctness: a repo either
# matches fleet.json or it does not, and splitting that over three PRs makes a
# half-synced repo a normal intermediate state instead of an anomaly.
DIR="$TMP/multi"
bash "$ROLLOUT" FAKE/x --render "$DIR" --only dependabot,release,release-please-config >/dev/null 2>&1
got=$(cd "$DIR" 2>/dev/null && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')
want=".github/dependabot.yml .github/release.yml release-please-config.json "
if [ "$got" = "$want" ]; then ok "X: --only takes a comma-separated list"
else bad "X: list" "wanted '$want' got '$got'"; fi

# The workflow stubs must be untouched by a repo-config sync — that is the
# whole reason for using --only instead of a full regeneration (#76).
if [ ! -d "$DIR/.github/workflows" ]; then ok "X: a repo-config sync stages no workflow stubs"
else bad "X: workflows" "a repo-config sync staged $(cd "$DIR/.github/workflows" && ls | tr '\n' ' ')"; fi

# A single name must keep behaving exactly as before.
DIR="$TMP/multi-one"
bash "$ROLLOUT" FAKE/x --render "$DIR" --only dependabot >/dev/null 2>&1
got=$(cd "$DIR" 2>/dev/null && find . -type f | sed 's|^\./||' | tr '\n' ' ')
if [ "$got" = ".github/dependabot.yml " ]; then ok "X: a single --only name is unchanged"
else bad "X: single" "wanted '.github/dependabot.yml ' got '$got'"; fi

# --- Y: every unresolved name is reported, not just the first --------------
# Stopping at the first would hide the rest of a bad list behind one name, and
# the operator fixes them one run at a time — across 75 repos that is 75 runs
# per typo.
OUT="$TMP/multi-bad.txt"
if bash "$ROLLOUT" FAKE/x --render "$TMP/multi-bad" --only dependabot,nope,alsonope >"$OUT" 2>&1; then
  bad "Y: bad list" "a list containing unknown names rendered successfully"
else
  if grep -q "nope" "$OUT" && grep -q "alsonope" "$OUT"; then
    ok "Y: every unresolved name in the list is reported"
  else
    bad "Y: bad list" "did not name both unresolved stubs: $(grep -o '::error::.*' "$OUT" | head -1)"
  fi
fi

# --- Z: a combined sync's title, branch and commit subject agree -----------
# On a single-commit PR GitHub squashes using the COMMIT subject, not the PR
# title, so the two must not diverge — a mismatch there once shipped a major
# nobody chose. `ci:` is the correct type: a stub sync ships no user-facing
# change and maps to the hidden changelog section.
# The title and branch must be DERIVED from the stubs requested. They were
# hardcoded to "repo-config" for any list — right for the three config stubs
# this was built for, and a lie for every other combination: `--only ci,claude`
# opened a branch and title announcing a repo-config sync, which is the kind of
# wrong label a reviewer trusts.
if grep -q 'ci: sync repo-config stubs' "$ROLLOUT"; then
  bad "Z: title" "the combined title is hardcoded to 'repo-config' regardless of which stubs were listed"
else ok "Z: the combined title is not a hardcoded category"; fi

if grep -q 'BRANCH="ci/sync-repo-config"' "$ROLLOUT"; then
  bad "Z: branch" "the combined branch is hardcoded to 'repo-config' regardless of which stubs were listed"
else ok "Z: the combined branch is not a hardcoded category"; fi

# The commit body must name what it regenerated. It once hardcoded
# templates/$ONLY.yml, naming templates that do not exist.
if grep -q 'Regenerated \$ONLY_PATH from fleet.json' "$ROLLOUT"; then
  ok "Z: the commit body names the resolved stub paths"
else bad "Z: commit body" "the commit body does not use the resolved paths"; fi

# And the PR body must list all of them, or a reviewer of a 3-file PR sees one.
BODY=$(bash "$ROLLOUT" FAKE/x --pr-body --only dependabot,release,release-please-config 2>/dev/null)
n=0
for f in .github/dependabot.yml .github/release.yml release-please-config.json; do
  printf '%s' "$BODY" | grep -qF -- "$f" && n=$((n+1))
done
if [ "$n" = 3 ]; then ok "Z: the PR body lists every file the sync regenerates"
else bad "Z: pr body" "listed $n of 3 files:$(printf '\n')$(printf '%s' "$BODY" | sed 's/^/       /')"; fi


# --- AA: the PR body names the stubs actually requested --------------------
# --pr-body prints exactly what --execute would post, and needs no network, so
# the naming is testable end-to-end. `--only ci,claude` must not describe
# itself as a repo-config sync.
BODY=$(bash "$ROLLOUT" FAKE/x --pr-body --only ci,claude 2>/dev/null)
if printf '%s' "$BODY" | grep -qi 'repo-config'; then
  bad "AA: mislabel" "a ci,claude sync describes itself as repo-config:$(printf '\n')$(printf '%s' "$BODY" | sed 's/^/       /')"
else ok "AA: a non-config combination is not labelled repo-config"; fi
for f in .github/workflows/ci.yml .github/workflows/claude.yml; do
  if printf '%s' "$BODY" | grep -qF -- "$f"; then ok "AA: body lists $f"
  else bad "AA: body" "does not list $f"; fi
done

# --- BB: a repeated name is one file, not two ------------------------------
# ONLY_PATH feeds the PR body and the commit message. Listing a file twice
# tells a reviewer the sync touched something it did not.
BODY=$(bash "$ROLLOUT" FAKE/x --pr-body --only dependabot,dependabot 2>/dev/null)
n=$(printf '%s' "$BODY" | grep -cF -- '.github/dependabot.yml')
if [ "$n" = 1 ]; then ok "BB: a repeated --only name is listed once"
else bad "BB: dedupe" "listed .github/dependabot.yml $n times"; fi

# Two spellings of one stub are one request, so it must not read as a list.
if printf '%s' "$BODY" | grep -qi 'Multi-stub sync'; then
  bad "BB: singular" "dependabot,dependabot was treated as a multi-stub sync"
else ok "BB: two spellings of one stub read as a single-stub sync"; fi

# --- CC: extension-stripping still works for every stub's own extension ----
# The rationale comment moved with the code; keep the behaviour pinned. Only
# `.yml` used to be stripped, so `--only release-please-config.json` errored
# while `--only ci.yml` worked.
for spelling in ci ci.yml release-please-config release-please-config.json; do
  rm -rf "$TMP/cc"
  if bash "$ROLLOUT" FAKE/x --render "$TMP/cc" --only "$spelling" >/dev/null 2>&1; then
    ok "CC: --only $spelling resolves"
  else bad "CC: --only $spelling" "did not resolve"; fi
done


# --- DD: dependabot's commit prefixes decide whether a bump ever ships ------
# release-please reads the SQUASH SUBJECT, which on a dependabot PR is its
# title, which comes from `commit-message.prefix`. Get it wrong and the failure
# is silent in the worst way: the bump merges, main is correct, and the fix
# never reaches a consumer because no release was cut. That is exactly how a
# widened peer range sat unpublished while four repos waited on it.
#
# Unset is not neutral either — dependabot INFERS a prefix from recent commit
# history, which is how this fleet ended up with `chore(deps)`, `build(deps-dev)`
# and `fix(deps)` simultaneously, with no config anywhere.
# FAKE/a renders dependabot-actions.yml — the actions-ONLY template, which has
# no runtime ecosystem at all. Without it the `prefix: "ci"` block in that file
# is the one copy nothing asserts, and an actions-only repo would be the one
# place a stray `fix` could cut releases unnoticed.
DIR="$TMP/actions-only"
bash "$ROLLOUT" FAKE/a --render "$DIR" --only dependabot >/dev/null 2>&1
if ruby -ryaml -e '
    d = YAML.safe_load(File.read(ARGV[0]))
    u = d["updates"] || []
    abort "expected only github-actions, got #{u.map { |x| x["package-ecosystem"] }.inspect}" \
      unless u.map { |x| x["package-ecosystem"] } == ["github-actions"]
    cm = u[0]["commit-message"] or abort "no commit-message"
    abort "prefix is #{cm["prefix"].inspect} — that would cut a release" unless cm["prefix"] == "ci"
  ' "$DIR/.github/dependabot.yml" 2>"$TMP/dd3.err"; then
  ok "DD: the actions-only template keeps bumps hidden (ci)"
else
  bad "DD: actions-only" "$(cat "$TMP/dd3.err")"
fi

for spec in "paths:npm" "gradle:gradle"; do
  dir="${spec%%:*}"; eco="${spec##*:}"
  f="$TMP/$dir/.github/dependabot.yml"
  [ -f "$f" ] || { bad "DD: $eco" "no rendered dependabot.yml at $f"; continue; }
  if ruby -ryaml -e '
      d = YAML.safe_load(File.read(ARGV[0]))
      u = (d["updates"] || []).find { |x| x["package-ecosystem"] == ARGV[1] } or abort "no #{ARGV[1]} entry"
      cm = u["commit-message"] or abort "no commit-message"
      abort "runtime prefix is #{cm["prefix"].inspect}, want fix" unless cm["prefix"] == "fix"
      abort "dev prefix is #{cm["prefix-development"].inspect}, want chore" unless cm["prefix-development"] == "chore"
      abort "no scope" unless cm["include"] == "scope"
    ' "$f" "$eco" 2>"$TMP/dd.err"; then
    ok "DD: $eco runtime bumps use fix (a patch release), dev bumps chore (hidden)"
  else
    bad "DD: $eco" "$(cat "$TMP/dd.err")"
  fi

  # The actions entry must NOT release: an action version ships nothing.
  if ruby -ryaml -e '
      d = YAML.safe_load(File.read(ARGV[0]))
      u = (d["updates"] || []).find { |x| x["package-ecosystem"] == "github-actions" } or abort "no actions entry"
      cm = u["commit-message"] or abort "actions entry has no commit-message"
      abort "actions prefix is #{cm["prefix"].inspect} — that would cut a release" unless cm["prefix"] == "ci"
    ' "$f" 2>"$TMP/dd2.err"; then
    ok "DD: $dir github-actions bumps stay hidden (ci)"
  else
    bad "DD: $dir actions" "$(cat "$TMP/dd2.err")"
  fi
done

# Whatever prefixes are chosen must be types release-please actually knows,
# or the commit is invisible to it rather than merely hidden.
if ruby -ryaml -rjson -e '
    types = JSON.parse(File.read(ARGV[0]))["packages"]["."]["changelog-sections"].map { |x| x["type"] }
    %w[fix chore ci].each { |t| abort "#{t} is not a changelog-sections type" unless types.include?(t) }
  ' "$HERE/templates/release-please-config.json" 2>/dev/null; then
  ok "DD: fix/chore/ci are all types release-please-config declares"
else
  bad "DD: contract" "a prefix was chosen that release-please-config.json does not declare"
fi

# --- EE: reusable_release renders the reusable release stub, and only then ----
# chrischall/workflows#283. The opt-in moves release-please into
# reusable-release-please.yml and adds the `republish_tag` escape hatch; the
# publish job stays in the stub so the npm/mcp-publisher OIDC identity does not
# move. Opt-in first because this is the merge-and-publish path for the whole
# fleet: a canary has to prove a real release through it before anyone else
# renders it. FAKE/x is the unopted control, FAKE/r the opted repo with a
# fly_dir (the deploy fragment reads the stub's release-please outputs, so every
# output it names must be one the reusable workflow declares), and FAKE/rs a
# pinned skill, whose sed range has to work in the new template too.
R_OFF="$TMP/r-off"; bash "$ROLLOUT" FAKE/x  --render "$R_OFF" >/dev/null
R_ON="$TMP/r-on";   bash "$ROLLOUT" FAKE/r  --render "$R_ON"  >/dev/null
R_PIN="$TMP/r-pin"; bash "$ROLLOUT" FAKE/rs --render "$R_PIN" >/dev/null

if grep -qE 'reusable-release-please|republish_tag' "$R_OFF/.github/workflows/release-please.yml"; then
  bad "EE: unset" "release-please.yml changed for a repo that did not opt in"
else ok "EE: unset renders the existing stub"; fi

cat > "$TMP/r-check.rb" <<'RUBY'
require 'yaml'
stub_path, reusable_path, pinned_path = ARGV
src  = File.read(stub_path)
stub = YAML.load(src)
on   = stub['on'] || stub[true]
errs = []
rp   = stub.dig('jobs', 'release-please') || {}
errs << "release-please job does not call the reusable (#{rp['uses'].inspect})" unless rp['uses'] == 'chrischall/workflows/.github/workflows/reusable-release-please.yml@main'
errs << "republish_tag not forwarded (#{rp.dig('with', 'republish_tag').inspect})" unless rp.dig('with', 'republish_tag') == '${{ inputs.republish_tag }}'
errs << "release_pat not passed from the PAT secret (#{rp.dig('secrets', 'release_pat').inspect})" unless rp.dig('secrets', 'release_pat') == '${{ secrets.RELEASE_PAT }}'
errs << 'workflow_dispatch has no republish_tag input' unless on.dig('workflow_dispatch', 'inputs', 'republish_tag')
pub = stub.dig('jobs', 'publish') || {}
errs << "publish is not gated on the resolved publish output (#{pub['if'].inspect})" unless pub['if'].to_s.include?("needs.release-please.outputs.publish == 'true'")
steps = pub['steps'] || []
co = steps.find { |s| s['uses'].to_s.start_with?('actions/checkout') } || {}
errs << "checkout ref is not the resolved tag (#{co.dig('with', 'ref').inspect})" unless co.dig('with', 'ref') == '${{ needs.release-please.outputs.tag }}'
mp = steps.find { |s| s['uses'].to_s.include?('mcp-publish') } || {}
errs << "mcp-publish version is not the resolved version (#{mp.dig('with', 'version').inspect})" unless mp.dig('with', 'version') == '${{ needs.release-please.outputs.version }}'
errs << "mcp-publish tag-name is not the resolved tag (#{mp.dig('with', 'tag-name').inspect})" unless mp.dig('with', 'tag-name') == '${{ needs.release-please.outputs.tag }}'
errs << 'deploy-runner fragment not appended' unless stub.dig('jobs', 'deploy-runner')
errs << 'unpinned repo renders a skill-path line or its comment' if src =~ /skill-path/
stub['jobs'].each { |n, j| (j['steps'] || []).each { |s| errs << "job #{n}: ${{ inside a run: body" if s['run'].to_s.include?('${{') } }

reusable = YAML.load_file(reusable_path)
declared = ((reusable['on'] || reusable[true]).dig('workflow_call', 'outputs') || {}).keys
used = src.scan(/needs\.release-please\.outputs\.([A-Za-z_]+)/).flatten.uniq
(used - declared).each { |o| errs << "stub reads needs.release-please.outputs.#{o}, which the reusable does not declare" }

pinned = YAML.load_file(pinned_path)
pmp = (pinned.dig('jobs', 'publish', 'steps') || []).find { |s| s['uses'].to_s.include?('mcp-publish') } || {}
errs << "pinned skill-path not inside mcp-publish with: (#{pmp.dig('with', 'skill-path').inspect})" unless pmp.dig('with', 'skill-path') == 'skills/one/SKILL.md'

abort(errs.join("\n")) unless errs.empty?
RUBY
if ruby "$TMP/r-check.rb" "$R_ON/.github/workflows/release-please.yml" \
     "$HERE/.github/workflows/reusable-release-please.yml" \
     "$R_PIN/.github/workflows/release-please.yml" 2>"$TMP/r-check.err"; then
  ok "EE: opted-in stub calls the reusable, forwards republish_tag, publishes the resolved tag, keeps fragments and pins"
else bad "EE: opted in" "$(cat "$TMP/r-check.err")"; fi

# The drift detector renders through the same branch: an opted-in repo holding
# exactly its rendered stubs is clean, not reported as drifted.
OUT="$TMP/out.txt"; ERR="$TMP/err.txt"
GH_FIXTURES="$R_ON" bash "$ROLLOUT" FAKE/r --check > "$OUT" 2> "$ERR"; CODE=$?
assert_has  EE "OK       FAKE/r"
assert_code EE 0

# --- FF: one repo, several ecosystems/directories (dependabot_extra) --------
# The template took ONE ecosystem per repo, so allotmint's and curtaincall's
# Next.js app under /web (and curtaincall's /ops/uptime-worker) got no
# Dependabot updates at all — a `next` with two critical advisories sat
# unwatched (workflows#307). A hand edit to their dependabot.yml would be
# reverted by the next rollout, so the extra directories are fleet.json data.
DIR="$TMP/multi"
bash "$ROLLOUT" FAKE/m --render "$DIR" --only dependabot >/dev/null 2>"$TMP/ff0.err"
# ONE npm entry for both directories (`directories:`), not one per directory:
# dependabot groups never span update entries, so two entries meant vitest 5,
# typescript 7 and @types/node 26 each arrived twice (curtaincall, 2026-09-24).
if ruby -ryaml -e '
    d = YAML.safe_load(File.read(ARGV[0]))
    u = d["updates"] || []
    got = u.map { |x| [x["package-ecosystem"], x["directory"] || x["directories"]] }
    want = [["gradle", "/"], ["npm", ["/web", "/ops/uptime-worker"]], ["github-actions", "/"]]
    abort "entries #{got.inspect}, want #{want.inspect}" unless got == want
    u.select { |x| x["package-ecosystem"] == "npm" }.each do |x|
      abort "npm entry has both directory and directories" if x.key?("directory")
      cm = x["commit-message"] or abort "no commit-message"
      abort "runtime prefix #{cm["prefix"].inspect}, want fix" unless cm["prefix"] == "fix"
      abort "dev prefix #{cm["prefix-development"].inspect}, want chore" unless cm["prefix-development"] == "chore"
      abort "no scope" unless cm["include"] == "scope"
      pats = x.dig("groups", "vitest", "patterns") || []
      abort "vitest pair not pinned" unless pats.include?("@vitest/coverage-v8")
      abort "carries the gradle ignore block" if x.key?("ignore")
    end
    g = u.find { |x| x["package-ecosystem"] == "gradle" }
    abort "the jaxb hold left the gradle entry" unless (g["ignore"] || []).any? { |i| i["dependency-name"] == "javax.xml.bind:jaxb-api" }
  ' "$DIR/.github/dependabot.yml" 2>"$TMP/ff1.err"; then
  ok "FF: dependabot_extra renders one npm entry over every extra directory (fix/chore, vitest pinned), ignore stays on the root entry"
else
  bad "FF: multi" "$(cat "$TMP/ff0.err" "$TMP/ff1.err" 2>/dev/null)"
fi

DIR="$TMP/multi-actions"
bash "$ROLLOUT" FAKE/ma --render "$DIR" --only dependabot >/dev/null 2>&1
if ruby -ryaml -e '
    u = YAML.safe_load(File.read(ARGV[0]))["updates"] || []
    got = u.map { |x| [x["package-ecosystem"], x["directory"] || x["directories"]] }
    abort "entries #{got.inspect}" unless got == [["npm", ["/web"]], ["github-actions", "/"]]
  ' "$DIR/.github/dependabot.yml" 2>"$TMP/ff2.err"; then
  ok "FF: dependabot_extra also works on the actions-only variant"
else
  bad "FF: actions variant" "$(cat "$TMP/ff2.err")"
fi

# An extra in the ROOT ecosystem merges into the root entry rather than adding
# a second npm entry beside it — and so it inherits the root's ignore holds.
DIR="$TMP/multi-root"
bash "$ROLLOUT" FAKE/mroot --render "$DIR" --only dependabot >/dev/null 2>"$TMP/ff3.err"
if ruby -ryaml -e '
    u = YAML.safe_load(File.read(ARGV[0]))["updates"] || []
    got = u.map { |x| [x["package-ecosystem"], x["directory"] || x["directories"]] }
    want = [["npm", ["/", "/web", "/tools/cli"]], ["github-actions", "/"]]
    abort "entries #{got.inspect}, want #{want.inspect}" unless got == want
    abort "npm root entry kept `directory:` beside `directories:`" if u[0].key?("directory")
    abort "the vitest-major hold left the merged entry" unless (u[0]["ignore"] || []).any? { |i| i["dependency-name"] == "vitest" }
  ' "$DIR/.github/dependabot.yml" 2>"$TMP/ff4.err"; then
  ok "FF: a root-ecosystem extra merges into the root entry (directories: [/, ...]) and keeps its ignore"
else
  bad "FF: root merge" "$(cat "$TMP/ff3.err" "$TMP/ff4.err" 2>/dev/null)"
fi

# github-actions is in every template, so an extra there merges into the
# template's own actions entry rather than needing a fragment of its own.
DIR="$TMP/multi-act"
bash "$ROLLOUT" FAKE/mact --render "$DIR" --only dependabot >/dev/null 2>"$TMP/ff5.err"
if ruby -ryaml -e '
    u = YAML.safe_load(File.read(ARGV[0]))["updates"] || []
    got = u.map { |x| [x["package-ecosystem"], x["directory"] || x["directories"]] }
    want = [["gradle", "/"], ["github-actions", ["/", "/tools/action"]]]
    abort "entries #{got.inspect}, want #{want.inspect}" unless got == want
  ' "$DIR/.github/dependabot.yml" 2>>"$TMP/ff5.err"; then
  ok "FF: a github-actions extra merges into the template actions entry"
else
  bad "FF: actions merge" "$(cat "$TMP/ff5.err")"
fi

# Neither marker may survive into a consumer repo, whether spliced or not.
for case in multi multi-actions multi-root multi-act paths gradle actions-only; do
  if grep -q '__DEPENDABOT_[A-Z_]*__' "$TMP/$case/.github/dependabot.yml" 2>/dev/null; then
    bad "FF: marker ($case)" "a dependabot_extra marker rendered literally"
  elif [ -f "$TMP/$case/.github/dependabot.yml" ]; then
    ok "FF: extra markers removed ($case)"
  else
    bad "FF: marker ($case)" "no rendered dependabot.yml to inspect"
  fi
done

# A bad extra is a hard error: the quiet failure is a valid config that simply
# watches nothing in the directory that needed it.
for spec in "mbad:has no fragment" "mdir:must be an absolute" "mdup:duplicates the root" \
            "mtwice:is listed twice" "mdots:must not contain" "meco:ecosystem must match"; do
  repo="FAKE/${spec%%:*}"; want="${spec#*:}"
  if bash "$ROLLOUT" "$repo" --render "$TMP/ff-$repo" --only dependabot >"$TMP/ff.out" 2>&1; then
    bad "FF: $repo" "rendered successfully instead of failing"
  elif grep -q "$want" "$TMP/ff.out"; then
    ok "FF: $repo fails with a named error ($want)"
  else
    bad "FF: $repo" "failed without the expected message: $(head -1 "$TMP/ff.out")"
  fi
done


# --- FF2: a hold on a SEPARATE extra entry (dependabot_extra_ignore) ------
# `dependabot_ignore` lands on the ROOT entry only; a separate extra entry never
# inherits it, because a hold is written for one ecosystem (a gradle JAXB hold
# means nothing to npm). So curtaincall's /web — which cannot take TypeScript 7
# until typescript-eslint admits it — had no way to hold it, and got the same
# failing major every week (#375). The fragment once held ESLint 10 too;
# curtaincall#402 took ESLint 10 by pinning `settings.react.version`, and the
# hold then kept 10.x patches out of /web for two weeks, so the fragment must
# name only what is still unloadable.
DIR="$TMP/multi-xign"
bash "$ROLLOUT" FAKE/mx --render "$DIR" --only dependabot >/dev/null 2>"$TMP/ff2x0.err"
if ruby -ryaml -e '
    u = YAML.safe_load(File.read(ARGV[0]))["updates"] || []
    npm = u.find { |x| x["package-ecosystem"] == "npm" } or abort "no npm entry"
    names = (npm["ignore"] || []).map { |i| i["dependency-name"] }
    abort "npm ignore #{names.inspect}, want typescript" unless names.include?("typescript")
    abort "npm ignore #{names.inspect}: the eslint hold was lifted by curtaincall#402" if names.include?("eslint")
    abort "the gradle hold leaked onto npm" if names.any? { |n| n.include?("jaxb") }
    g = u.find { |x| x["package-ecosystem"] == "gradle" }
    gn = (g["ignore"] || []).map { |i| i["dependency-name"] }
    abort "the jaxb hold left the gradle entry" unless gn.include?("javax.xml.bind:jaxb-api")
    abort "the npm hold leaked onto gradle" if gn.include?("typescript")
    abort "github-actions got an ignore" if u.find { |x| x["package-ecosystem"] == "github-actions" }.key?("ignore")
  ' "$DIR/.github/dependabot.yml" 2>"$TMP/ff2x1.err"; then
  ok "FF2: dependabot_extra_ignore splices its fragment into the extra entry only"
else
  bad "FF2: extra ignore" "$(cat "$TMP/ff2x0.err" "$TMP/ff2x1.err" 2>/dev/null)"
fi
if grep -q '__DEPENDABOT_[A-Z_]*__' "$DIR/.github/dependabot.yml" 2>/dev/null; then
  bad "FF2: marker" "a dependabot marker rendered literally"
else
  ok "FF2: extra-ignore marker removed (spliced)"
fi

# Hard errors, for the same reason as a missing root fragment: the quiet
# failure is a config that looks right and has simply lost the hold.
for spec in "mxbad:has no fragment" "mxfmt:must be <ecosystem>:<fragment>" \
            "mxtwice:names npm twice" \
            "mxnone:no separate npm extra entry" "mxroot:no separate npm extra entry"; do
  repo="FAKE/${spec%%:*}"; want="${spec#*:}"
  if bash "$ROLLOUT" "$repo" --render "$TMP/ff2-$repo" --only dependabot >"$TMP/ff2.out" 2>&1; then
    bad "FF2: $repo" "rendered successfully instead of failing"
  elif grep -qF "$want" "$TMP/ff2.out"; then
    ok "FF2: $repo fails with a named error ($want)"
  else
    bad "FF2: $repo" "failed without the expected message: $(head -1 "$TMP/ff2.out")"
  fi
done


# --- GG: grouping — majors, security fixes, and nothing left ungrouped -----
# curtaincall's first dependabot_extra run opened 11 PRs, because majors were
# excluded from every dev/prod group and so each one was a PR of its own.
# Every entry now carries a majors group per dependency type and a `security`
# group that catches same-day advisories as ONE PR. Version groups keep no
# `applies-to`, so they default to version-updates and never swallow a
# security fix into a PR that also carries unrelated majors.
cat > "$TMP/gg.rb" <<'RUBY'
require 'yaml'
# Dependabot's PatternSpecificityCalculator, as the npm template's comment
# documents it. The highest-scoring matching group wins.
def score(pats, name)
  return 500 if pats.nil?
  pats.map do |p|
    next 1000 if p == name
    next nil unless File.fnmatch(p, name)
    next 500 unless p.include?('*')
    100 - 10 * p.count('*') + [p.length - 5, 0].max
  end.compact.max
end
def winner(groups, name, dep_type, update)
  cands = groups.select do |_, g|
    g['applies-to'].nil? &&
      (g['dependency-type'].nil? || g['dependency-type'] == dep_type) &&
      (g['update-types'] || %w[major minor patch]).include?(update)
  end
  cands.map { |n, g| [n, score(g['patterns'], name)] }.reject { |_, s| s.nil? }.max_by { |_, s| s }&.first
end
errs = []
ARGV.each do |f|
  src = File.read(f)
  errs << "#{f}: carries a cooldown" if src =~ /^\s*cooldown:/
  (YAML.safe_load(src)['updates'] || []).each do |u|
    at = "#{f} #{u['package-ecosystem']} #{(u['directory'] || u['directories']).inspect}"
    g = u['groups'] || {}
    sec = g['security']
    errs << "#{at}: no security group" unless sec
    if sec
      errs << "#{at}: security group applies-to #{sec['applies-to'].inspect}" unless sec['applies-to'] == 'security-updates'
      errs << "#{at}: security group patterns #{sec['patterns'].inspect}" unless sec['patterns'] == ['*']
    end
    g.each { |n, x| errs << "#{at}: version group #{n} has applies-to #{x['applies-to'].inspect}" if n != 'security' && x.key?('applies-to') }
    want = case u['package-ecosystem']
           when 'npm' then { 'production-majors' => 'production', 'dev-majors' => 'development' }
           when 'gradle' then { 'majors' => nil }
           when 'github-actions' then { 'actions-majors' => nil }
           when 'swift', 'uv' then { 'majors' => nil }
           else {}
           end
    want.each do |n, dt|
      x = g[n] or (errs << "#{at}: no #{n} group"; next)
      errs << "#{at}: #{n} update-types #{x['update-types'].inspect}" unless x['update-types'] == ['major']
      errs << "#{at}: #{n} dependency-type #{x['dependency-type'].inspect}" unless x['dependency-type'] == dt
    end
    next unless u['package-ecosystem'] == 'npm'
    # The vitest pair must still beat dev-majors on a MAJOR: exact names score
    # 1000, a pattern-less group 500. Were it the other way round, a vitest
    # major would split across the two groups and deadlock on ERESOLVE.
    %w[vitest @vitest/coverage-v8].each do |dep|
      w = winner(g, dep, 'development', 'major')
      errs << "#{at}: a #{dep} major goes to #{w.inspect}, not vitest" unless w == 'vitest'
    end
    { %w[typescript development] => 'dev-majors', %w[next production] => 'production-majors' }.each do |(dep, dt), exp|
      w = winner(g, dep, dt, 'major')
      errs << "#{at}: a #{dt} #{dep} major goes to #{w.inspect}, want #{exp}" unless w == exp
    end
  end
end
abort errs.join("\n") unless errs.empty?
RUBY
# The SwiftPM and uv variants (JJ) render here too, so the grouping contract
# covers every root template, not just the ones that predate them.
bash "$ROLLOUT" FAKE/sw --render "$TMP/swift" --only dependabot >/dev/null 2>&1
bash "$ROLLOUT" FAKE/uv --render "$TMP/uv" --only dependabot >/dev/null 2>&1
files=()
for case in paths gradle actions-only multi multi-actions multi-root multi-act swift uv; do
  files+=("$TMP/$case/.github/dependabot.yml")
done
if ruby "$TMP/gg.rb" "${files[@]}" 2>"$TMP/gg.err"; then
  ok "GG: every entry has a security group and its majors groups; vitest still wins its majors"
else
  bad "GG: groups" "$(cat "$TMP/gg.err")"
fi

# A repo-specific hold must survive the new groups: an ignored dependency stays
# ignored, it does not become a grouped major.
DIR="$TMP/gg-ignore"
bash "$ROLLOUT" FAKE/i --render "$DIR" --only dependabot >/dev/null 2>&1
if ruby -ryaml -e '
    u = YAML.safe_load(File.read(ARGV[0]))["updates"].find { |x| x["package-ecosystem"] == "npm" }
    names = (u["ignore"] || []).map { |i| i["dependency-name"] }
    abort "ignore lost: #{names.inspect}" unless (%w[vitest] - names).empty?
    abort "no dev-majors beside the ignore" unless u.dig("groups", "dev-majors")
  ' "$DIR/.github/dependabot.yml" 2>"$TMP/gg2.err"; then
  ok "GG: ignore fragments still apply beside the majors groups"
else
  bad "GG: ignore" "$(cat "$TMP/gg2.err")"
fi

# --- HH: the hosted-connector deploy path is retired --------------------------
# chrischall/mcp-connector was archived (2026-10-05) and no fleet repo set
# `connector`. The key, its templates and its reusable workflow are gone, so
# nothing may still render or advertise a Worker deploy, and `fly_dir` must
# stand on its own: a Fly-only repo gets deploy-runner and nothing after it.
for f in .github/workflows/reusable-mcp-connector-deploy.yml templates/deploy-connector.yml \
         templates/fragments/deploy-connector-job.yml \
         templates/fragments/deploy-connector-job-after-fly.yml \
         templates/fragments/dependabot-ignore-gogcli-peers.yml; do
  if [ -e "$HERE/$f" ]; then bad "HH: $f" "still exists"
  else ok "HH: $f removed"; fi
done
if grep -qiE 'CONNECTOR|deploy-connector' "$HERE/scripts/rollout.sh"; then
  bad "HH: rollout.sh" "still reads or renders the connector key: $(grep -niE 'CONNECTOR|deploy-connector' "$HERE/scripts/rollout.sh" | head -3)"
else ok "HH: rollout.sh has no connector branch"; fi
if jq -e '.defaults | has("connector")' "$HERE/fleet.json" >/dev/null ||
   jq -e '.repos[] | select(has("connector") or .repo == "chrischall/mcp-connector")' "$HERE/fleet.json" >/dev/null; then
  bad "HH: fleet.json" "still carries the connector key or the archived mcp-connector repo"
else ok "HH: fleet.json has no connector key and no mcp-connector entry"; fi
HDR=$(bash "$ROLLOUT" FAKE/r 2>/dev/null | grep '^=== ')
case "$HDR" in
  *connector=*) bad "HH: header" "dry-run header still reports connector=: $HDR" ;;
  *fly=server*) ok "HH: dry-run header reports fly without a connector field" ;;
  *)            bad "HH: header" "unexpected header: $HDR" ;;
esac
# Captured first: under pipefail, `grep -q` closing the pipe early turns a
# match into a failed pipeline, and the check would pass on exactly the text
# it exists to catch.
BODY=$(bash "$ROLLOUT" FAKE/r --pr-body 2>/dev/null)
if ! printf '%s' "$BODY" | grep -q 'deploy-runner'; then
  bad "HH: pr body" "lost the deploy-runner bullet: $BODY"
elif printf '%s\n' "$BODY" | grep -qi 'deploy-connector\|worker'; then
  bad "HH: pr body" "still advertises a Worker deploy"
else ok "HH: pr body names no Worker deploy"; fi
if [ -e "$R_ON/.github/workflows/deploy-connector.yml" ] ||
   ruby -ryaml -e 'j = YAML.load_file(ARGV[0])["jobs"]; abort unless j.keys.any? { |k| k.include?("connector") }' \
     "$R_ON/.github/workflows/release-please.yml" 2>/dev/null; then
  bad "HH: fly-only render" "a fly_dir repo still renders a connector job or stub"
else ok "HH: a fly_dir repo renders deploy-runner alone"; fi
if grep -qi 'connector\|worker' "$HERE/templates/fragments/deploy-fly-job.yml"; then
  bad "HH: deploy-fly-job.yml" "its comment still assumes a Worker job follows"
else ok "HH: deploy-fly-job.yml stands alone"; fi

# --- II: archived repos leave fleet.json --------------------------------------
# nullnet-app/aikidsbook and nullnet-app/aikidsbook-backend were archived
# (2026-10-07). An archived repo rejects pushes, so a sweep that still lists one
# fails on it; like mcp-connector (HH), they leave fleet.json.
for r in nullnet-app/aikidsbook nullnet-app/aikidsbook-backend; do
  if jq -e --arg r "$r" '.repos[] | select(.repo == $r)' "$HERE/fleet.json" >/dev/null; then
    bad "II: fleet.json" "still lists the archived $r"
  else ok "II: fleet.json has no $r entry"; fi
done

# --- JJ: SwiftPM and uv repos watch their own manifests ----------------------
# fleet-audit#360 (apple-swift-mcp) and #640 (outlook-to-pdf): with only
# npm/gradle/actions variants, a Package.swift or a pyproject.toml/uv.lock repo
# rendered the actions-only config. That config is VALID, which is the problem:
# dependabot ran green every week and never looked at a single dependency.
for spec in "FAKE/sw:swift" "FAKE/uv:uv"; do
  repo="${spec%%:*}"; eco="${spec##*:}"
  DIR="$TMP/$eco"
  bash "$ROLLOUT" "$repo" --render "$DIR" --only dependabot >/dev/null 2>"$TMP/jj.err"
  f="$DIR/.github/dependabot.yml"
  [ -f "$f" ] || { bad "JJ: $eco" "no rendered dependabot.yml: $(cat "$TMP/jj.err")"; continue; }
  if grep -q '__[A-Z_]*__' "$f"; then
    bad "JJ: $eco markers" "a placeholder rendered literally: $(grep -n '__[A-Z_]*__' "$f")"
  else ok "JJ: $eco renders with every marker consumed"; fi
  if ruby -ryaml -e '
      eco = ARGV[1]
      u = YAML.safe_load(File.read(ARGV[0]))["updates"] || []
      got = u.map { |x| x["package-ecosystem"] }
      abort "ecosystems #{got.inspect}, want [#{eco}, github-actions]" unless got == [eco, "github-actions"]
      e = u[0]
      abort "#{eco} watches #{e["directory"].inspect}, want /" unless e["directory"] == "/"
      cm = e["commit-message"] or abort "no commit-message (dependabot would infer one from git history)"
      abort "prefix #{cm["prefix"].inspect}, want fix — a bump changes what ships" unless cm["prefix"] == "fix"
      abort "no scope" unless cm["include"] == "scope"
      # Only uv documents prefix-development; swift does not, so the swift
      # entry must not carry a key dependabot would reject or ignore.
      want_dev = eco == "uv" ? "chore" : nil
      abort "prefix-development #{cm["prefix-development"].inspect}, want #{want_dev.inspect}" unless cm["prefix-development"] == want_dev
      g = e["groups"] || {}
      mp = g["#{eco}-dependencies"] or abort "no #{eco}-dependencies group"
      abort "#{eco}-dependencies update-types #{mp["update-types"].inspect}" unless mp["update-types"] == %w[minor patch]
      # Neither ecosystem documents `dependency-type` in groups (npm and pip
      # do), so a production/development split would be config dependabot
      # does not honour — every group here must be type-agnostic.
      g.each { |n, x| abort "group #{n} sets dependency-type, unsupported for #{eco}" if x.key?("dependency-type") }
    ' "$f" "$eco" 2>"$TMP/jj2.err"; then
    ok "JJ: $eco watches / with fix-prefixed, type-agnostic groups beside github-actions"
  else
    bad "JJ: $eco" "$(cat "$TMP/jj2.err")"
  fi
done

# A hold has to reach these entries too, or a SwiftPM/uv repo needing one is
# pushed back to `dependabot: none` — the opt-out the fragments replaced.
bash "$ROLLOUT" FAKE/swi --render "$TMP/jj-ign" --only dependabot >/dev/null 2>&1
if ruby -ryaml -e '
    u = YAML.safe_load(File.read(ARGV[0]))["updates"].find { |x| x["package-ecosystem"] == "swift" }
    abort "ignore did not splice onto the swift entry" if (u["ignore"] || []).empty?
  ' "$TMP/jj-ign/.github/dependabot.yml" 2>/dev/null; then
  ok "JJ: dependabot_ignore splices onto the swift entry"
else bad "JJ: swift ignore" "the __DEPENDABOT_IGNORE__ marker is missing from dependabot-swift.yml"; fi

# The audit's repos, pinned: each one's ROOT manifest decides its variant.
for spec in chrischall/apple-swift-mcp:swift chrischall/swift-mail-automation:swift \
            chrischall/swift-notes-automation:swift chrischall/swift-photos-automation:swift \
            chrischall/outlook-to-pdf:uv; do
  r="${spec%%:*}"; want="${spec##*:}"
  got=$(jq -r --arg r "$r" '.repos[] | select(.repo == $r) | .dependabot // .defaults.dependabot' "$HERE/fleet.json")
  if [ "$got" = "$want" ]; then ok "JJ: $r selects dependabot: $want"
  else bad "JJ: $r" "fleet.json selects dependabot: ${got:-<missing>}, want $want"; fi
done

# --- KK: a JSON stub drifts on content, not key order --------------------------
# release-please-config.json is JSON: release-please reads keys, not their
# order. alexa-mcp, concur-mcp and iaqualink-mcp held exactly the rendered
# values with keys in another order, and the detector reported all three as
# drift (workflows#315) — a "fix" PR for each would have changed nothing.
DIR=$(fixtures kk)
jq -S . "$DIR/release-please-config.json" > "$DIR/rpc.tmp" && mv "$DIR/rpc.tmp" "$DIR/release-please-config.json"
if cmp -s "$DIR/release-please-config.json" "$CANON/release-please-config.json"; then
  bad "KK: setup" "jq -S did not reorder the canonical config, so this case proves nothing"
fi
run_check "$DIR"
assert_lacks KK "DRIFT    FAKE/x/release-please-config.json"
assert_code  KK 0
# ...but a changed VALUE is still drift, and its diff is still printed.
jq '.packages["."]["release-type"] = "python"' "$CANON/release-please-config.json" > "$DIR/release-please-config.json"
run_check "$DIR"
assert_has  KK "DRIFT    FAKE/x/release-please-config.json"
assert_has  KK "python"
assert_code KK 1
assert_clean_stderr KK

# --- LL: `lockfix: gradle-verify` and its `lockfix_gradle_tasks` ------------
# Gradle dependency verification makes every Gradle dependabot bump arrive
# with stale checksums, so the gradle-verify stub regenerates
# gradle/verification-metadata.xml on ubuntu. The task list is per repo (it is
# every task CI runs, plus any property that widens resolution), so it lives
# in fleet.json and is substituted into the stub — and both ways of getting
# that wrong are hard errors, because both quiet versions are a stub that
# looks fine and regenerates the wrong thing (or nothing).
LL_GV="$TMP/ll-gv"
if bash "$ROLLOUT" FAKE/gv --render "$LL_GV" --only dependabot-lockfix >/dev/null 2>"$TMP/ll-gv.err"; then
  ok "LL: gradle-verify renders"
else bad "LL: gradle-verify render" "$(cat "$TMP/ll-gv.err")"; fi
LL_STUB="$LL_GV/.github/workflows/dependabot-lockfix.yml"

cat > "$TMP/ll-check.rb" <<'RUBY'
require 'yaml'
src  = File.read(ARGV[0])
job  = (YAML.safe_load(src)['jobs'] || {})['lockfix'] || {}
w    = job['with'] || {}
errs = []
errs << "unsubstituted placeholder #{src[/__[A-Z_]+__/]}" if src =~ /__[A-Z_]+__/
errs << "uses #{job['uses'].inspect}" unless job['uses'] == 'chrischall/workflows/.github/workflows/reusable-dependabot-lockfix.yml@main'
{ 'java-version' => '25',
  'commit-paths' => 'gradle/verification-metadata.xml kotlin-js-store/yarn.lock',
  'append-only-paths' => 'gradle/verification-metadata.xml',
  'host-tool-checksums' => true,
  'commit-message' => 'fix(deps): regenerate Gradle verification metadata after dependabot bump',
}.each { |k, v| errs << "#{k} is #{w[k].inspect}, want #{v.inspect}" unless w[k] == v }
errs << "release_pat is #{job.dig('secrets', 'release_pat').inspect}" unless job.dig('secrets', 'release_pat') == '${{ secrets.RELEASE_PAT }}'
cmd = w['lockfix-command'].to_s
errs << 'lockfix-command lacks the task list' unless cmd.include?('--write-verification-metadata sha256 --continue -Pfake.widen :a:build :b:bundleRelease -x test -x check')
abort errs.join("\n") unless errs.empty?
File.write(ARGV[1], cmd)
RUBY
if ruby "$TMP/ll-check.rb" "$LL_STUB" "$TMP/ll-cmd.sh" 2>"$TMP/ll-check.err"; then
  ok "LL: the stub calls the reusable with the gradle-verify inputs and the tasks substituted"
else bad "LL: stub shape" "$(cat "$TMP/ll-check.err")"; fi

# The command itself, run as the reusable's `run:` step runs it (bash -e,
# pipefail) against a fake ./gradlew. A build task that fails AFTER
# resolution must not stop the metadata reaching the packaging step: a bump
# that breaks compilation should still get its checksums, so CI shows the
# real error rather than `Dependency verification failed`.
ll_run() { # ll_run <case> <yarn rc> <regen rc> -> sets LL_DIR, LL_CODE, LL_OUT
  LL_DIR="$TMP/ll-run-$1"; rm -rf "$LL_DIR"; mkdir -p "$LL_DIR/gradle"
  cat > "$LL_DIR/gradlew" <<'GRADLEW'
#!/usr/bin/env bash
echo "$*" >> calls.log
case " $* " in
  *" kotlinUpgradeYarnLock "*) exit "$LL_YARN_RC" ;;
  *" --write-verification-metadata "*)
    echo '<verification-metadata/>' > gradle/verification-metadata.xml
    exit "$LL_REGEN_RC" ;;
esac
exit 99
GRADLEW
  chmod +x "$LL_DIR/gradlew"
  LL_OUT=$(cd "$LL_DIR" && LL_YARN_RC=$2 LL_REGEN_RC=$3 \
             bash --noprofile --norc -eo pipefail "$TMP/ll-cmd.sh" 2>&1)
  LL_CODE=$?
}

ll_run ok 0 0
if [ "$LL_CODE" = 0 ] && ! grep -q '::warning::' <<<"$LL_OUT"; then
  ok "LL: a clean regen exits 0 without a warning"
else bad "LL: clean regen" "exit $LL_CODE: $LL_OUT"; fi
if [ "$(sed -n 2p "$LL_DIR/calls.log")" = "--write-verification-metadata sha256 --continue -Pfake.widen :a:build :b:bundleRelease -x test -x check" ] \
   && grep -qx -- '.*kotlinUpgradeYarnLock' <(sed -n 1p "$LL_DIR/calls.log"); then
  ok "LL: the yarn lock is upgraded first, then the metadata regenerated over the fleet task list"
else bad "LL: call order" "$(cat "$LL_DIR/calls.log")"; fi
# The yarn step runs before the metadata is regenerated, so a bump to a
# plugin it resolves would fail verification there and never reach the regen.
if grep -q -- '--dependency-verification lenient' <(sed -n 1p "$LL_DIR/calls.log"); then
  ok "LL: the yarn step does not fail on the stale checksums it is about to replace"
else bad "LL: yarn step verification" "$(sed -n 1p "$LL_DIR/calls.log")"; fi

ll_run broken 0 1
if [ "$LL_CODE" = 0 ] && grep -q '::warning::' <<<"$LL_OUT" && [ -s "$LL_DIR/gradle/verification-metadata.xml" ]; then
  ok "LL: a build task failing after resolution warns and still hands over the metadata"
else bad "LL: failing build" "exit $LL_CODE: $LL_OUT"; fi

ll_run yarn 1 0
if [ "$LL_CODE" != 0 ] && [ "$(wc -l < "$LL_DIR/calls.log" | tr -d ' ')" = 1 ]; then
  ok "LL: a failing yarn-lock upgrade fails the step before any regen"
else bad "LL: failing yarn step" "exit $LL_CODE, calls: $(cat "$LL_DIR/calls.log")"; fi

ll_err() { # ll_err <repo> <needle> <label>
  if bash "$ROLLOUT" "$1" --render "$TMP/ll-err-$1" --only dependabot-lockfix >"$TMP/ll-err.txt" 2>&1; then
    bad "LL: $3" "$1 rendered successfully instead of failing"
  elif grep -qF -- "$2" "$TMP/ll-err.txt"; then ok "LL: $3 is a named hard error"
  else bad "LL: $3" "failed, but without '$2': $(head -1 "$TMP/ll-err.txt")"; fi
}
ll_err FAKE/gvempty "lockfix_gradle_tasks is empty" "gradle-verify with no task list"
ll_err FAKE/gvstray "lockfix_gradle_tasks is set" "a task list on lockfix: gradle"
ll_err FAKE/gvnone  "lockfix_gradle_tasks is set" "a task list with no lockfix"

# A repo without the key renders exactly as before: the plain gradle stub,
# nothing of gradle-verify in it.
LL_GL="$TMP/ll-gl"
bash "$ROLLOUT" FAKE/gl --render "$LL_GL" --only dependabot-lockfix >/dev/null 2>&1
sed -e 's|__JAVA_VERSION__|25|g' -e 's|__PAT_SECRET__|RELEASE_PAT|g' \
  "$HERE/templates/dependabot-lockfix-gradle.yml" > "$TMP/ll-gl.want"
if cmp -s "$TMP/ll-gl.want" "$LL_GL/.github/workflows/dependabot-lockfix.yml"; then
  ok "LL: a lockfix: gradle repo without the key renders the unchanged gradle stub"
else bad "LL: gradle control" "$(diff "$TMP/ll-gl.want" "$LL_GL/.github/workflows/dependabot-lockfix.yml" 2>&1 | head -20)"; fi

# --- NN: `dependabot_groups` splices a repo-specific group FIRST -----------
# SKIE disables itself off a Mac, so the ubuntu lockfix can never pin a SKIE
# bump (mcp-host-app#424). A SKIE group of its own keeps that the one PR that
# needs a Mac regen. Dependabot hands a dependency to the MOST SPECIFIC
# matching group, so the fragment must name SKIE exactly: the first version's
# wildcard lost SKIE to gradle-dependencies (encore#251).
DIR="$TMP/grp"
bash "$ROLLOUT" FAKE/grp --render "$DIR" --only dependabot >/dev/null 2>&1
if ruby -ryaml -e '
    d = YAML.safe_load(File.read(ARGV[0]))
    g = d["updates"][0]["groups"]
    abort "groups=#{g.keys.inspect}" unless g.keys.first == "skie" && g.key?("gradle-dependencies")
    # Dependabot assigns a dependency to the MOST SPECIFIC group, not the first:
    # a wildcard pattern lost to gradle-dependencies (encore#251: "Skipping
    # co.touchlab.skie for group skie - belongs to more specific group"). An
    # exact name scores 1000 against an unpatterned group of 500, as the npm
    # template vitest group relies on.
    abort "patterns=#{g["skie"].inspect}" unless g["skie"]["patterns"] == ["co.touchlab.skie"]
    abort "update-types=#{g["skie"].inspect}" unless g["skie"]["update-types"] == %w[major minor patch]
  ' "$DIR/.github/dependabot.yml" 2>"$TMP/nn.err"; then
  ok "NN1: dependabot_groups splices the group first under the root entry"
else bad "NN1: dependabot_groups splices the group first under the root entry" "$(cat "$TMP/nn.err")"; fi

bash "$ROLLOUT" FAKE/m --render "$TMP/grp-off" --only dependabot >/dev/null 2>&1
if ! grep -q '__DEPENDABOT_GROUPS__' "$DIR/.github/dependabot.yml" "$TMP/grp-off/.github/dependabot.yml" \
   && ruby -ryaml -e 'g = YAML.safe_load(File.read(ARGV[0]))["updates"][0]["groups"]; abort g.keys.inspect unless g.keys.first == "gradle-dependencies"' \
        "$TMP/grp-off/.github/dependabot.yml" 2>"$TMP/nn.err"; then
  ok "NN2: the marker never survives, and a repo without the key keeps the template's groups"
else bad "NN2: the marker never survives, and a repo without the key keeps the template's groups" "$(cat "$TMP/nn.err")"; fi

OUT="$TMP/grpbad.txt"
if bash "$ROLLOUT" FAKE/grpbad --render "$TMP/grpbad" --only dependabot >"$OUT" 2>&1; then
  bad "NN3: an unknown dependabot_groups name is a hard error" "rendered successfully"
elif grep -q "dependabot_groups 'no-such-group' has no fragment" "$OUT"; then
  ok "NN3: an unknown dependabot_groups name is a hard error"
else bad "NN3: an unknown dependabot_groups name is a hard error" "$(head -2 "$OUT")"; fi

OUT="$TMP/grpnpm.txt"
if bash "$ROLLOUT" FAKE/grpnpm --render "$TMP/grpnpm" --only dependabot >"$OUT" 2>&1; then
  bad "NN4: dependabot_groups on a template with no groups marker is a hard error" "rendered successfully"
elif grep -q "dependabot_groups" "$OUT"; then
  ok "NN4: dependabot_groups on a template with no groups marker is a hard error"
else bad "NN4: dependabot_groups on a template with no groups marker is a hard error" "$(head -2 "$OUT")"; fi

# --- OO: `release: library` — an npm library with no skill, .mcpb or registry -
# mcp-utils, opencode-copilot-plugin (and the shape fetchproxy/mcp-host
# hand-roll) each carried a near-copy of one publish job: checkout the tag,
# setup-node, strip always-auth, npm ci/build/test, skip-if-published, publish
# with provenance — and none of them waited for npm to serve what it accepted.
# The library stub renders that job once, on mcp-publish with every MCP-only
# artifact switched off and wait-for-npm on. The job stays in the stub (OIDC).
LIB="$TMP/lib";       bash "$ROLLOUT" FAKE/lib    --render "$LIB"    >/dev/null 2>"$TMP/lib.err" \
  || bad "OO: FAKE/lib renders" "$(cat "$TMP/lib.err")"
LIBENV="$TMP/libenv"; bash "$ROLLOUT" FAKE/libenv --render "$LIBENV" >/dev/null 2>"$TMP/libenv.err" \
  || bad "OO: FAKE/libenv renders" "$(cat "$TMP/libenv.err")"
cat > "$TMP/lib-check.rb" <<'RUBY'
require 'yaml'
plain_path, env_path, reusable_path, action_path = ARGV
errs = []
[[plain_path, nil, 'npm test'], [env_path, 'npm-publish', 'npm run typecheck && npm test']].each do |path, env, test|
  src  = File.read(path)
  stub = YAML.load(src)
  on   = stub['on'] || stub[true]
  tag  = File.basename(File.dirname(File.dirname(File.dirname(path))))
  errs << "#{tag}: unrendered placeholder #{src[/__[A-Z_]+__/]}" if src =~ /__[A-Z_]+__/
  rp = stub.dig('jobs', 'release-please') || {}
  errs << "#{tag}: release-please job does not call the reusable" unless rp['uses'] == 'chrischall/workflows/.github/workflows/reusable-release-please.yml@main'
  errs << "#{tag}: republish_tag not forwarded" unless rp.dig('with', 'republish_tag') == '${{ inputs.republish_tag }}'
  errs << "#{tag}: workflow_dispatch has no republish_tag input" unless on.dig('workflow_dispatch', 'inputs', 'republish_tag')
  pub = stub.dig('jobs', 'publish') || {}
  cond = pub['if'].to_s
  errs << "#{tag}: publish not gated on the resolved publish output (#{cond.inspect})" unless cond.include?("needs.release-please.outputs.publish == 'true'")
  errs << "#{tag}: publish not bound to main (#{cond.inspect})" unless cond.include?("github.ref == 'refs/heads/main'")
  errs << "#{tag}: environment #{pub['environment'].inspect}, want #{env.inspect}" unless pub['environment'] == env
  errs << "#{tag}: renders an empty environment line" if env.nil? && src =~ /^\s*environment:/
  errs << "#{tag}: publish job lacks id-token: write" unless pub.dig('permissions', 'id-token') == 'write'
  steps = pub['steps'] || []
  co = steps.find { |s| s['uses'].to_s.start_with?('actions/checkout') } || {}
  errs << "#{tag}: checkout ref is not the resolved tag" unless co.dig('with', 'ref') == '${{ needs.release-please.outputs.tag }}'
  mp = steps.find { |s| s['uses'].to_s.include?('mcp-publish') } || {}
  w = mp['with'] || {}
  errs << "#{tag}: mcp-publish version is not the resolved version" unless w['version'] == '${{ needs.release-please.outputs.version }}'
  errs << "#{tag}: mcp-publish tag-name is not the resolved tag" unless w['tag-name'] == '${{ needs.release-please.outputs.tag }}'
  %w[publish-skill publish-mcpb publish-registry publish-clawhub].each do |k|
    errs << "#{tag}: #{k} is #{w[k].inspect}, want \"false\" (a library ships none of it)" unless w[k] == 'false'
  end
  errs << "#{tag}: wait-for-npm is #{w['wait-for-npm'].inspect}, want \"true\"" unless w['wait-for-npm'] == 'true'
  errs << "#{tag}: test-command #{w['test-command'].inspect} != #{test.inspect}" unless w['test-command'] == test
  errs << "#{tag}: node-version #{w['node-version'].inspect}" unless w['node-version'] == '26'
  errs << "#{tag}: renders a skill-path" if src =~ /skill-path/
  stub['jobs'].each { |n, j| (j['steps'] || []).each { |s| errs << "#{tag}: job #{n}: ${{ inside a run: body" if s['run'].to_s.include?('${{') } }
  reusable = YAML.load_file(reusable_path)
  declared = ((reusable['on'] || reusable[true]).dig('workflow_call', 'outputs') || {}).keys
  (src.scan(/needs\.release-please\.outputs\.([A-Za-z_]+)/).flatten.uniq - declared).each { |o| errs << "#{tag}: reads undeclared output #{o}" }
end
# Every input the stub passes must exist on mcp-publish, and the two new ones
# must default to the OLD behaviour: every consumer pins @main, so a default
# that changed what an MCP repo's release does would ship fleet-wide.
inputs = YAML.load_file(action_path)['inputs'] || {}
w = ((YAML.load_file(plain_path).dig('jobs', 'publish', 'steps') || []).find { |s| s['uses'].to_s.include?('mcp-publish') } || {})['with'] || {}
(w.keys - inputs.keys).each { |k| errs << "stub passes #{k}, which mcp-publish does not declare" }
errs << "mcp-publish test-command default #{inputs.dig('test-command', 'default').inspect}, want \"\"" unless inputs.dig('test-command', 'default') == ''
errs << "mcp-publish wait-for-npm default #{inputs.dig('wait-for-npm', 'default').inspect}, want \"false\"" unless inputs.dig('wait-for-npm', 'default') == 'false'
abort(errs.join("\n")) unless errs.empty?
RUBY
if ruby "$TMP/lib-check.rb" "$LIB/.github/workflows/release-please.yml" \
     "$LIBENV/.github/workflows/release-please.yml" \
     "$HERE/.github/workflows/reusable-release-please.yml" \
     "$HERE/.github/actions/mcp-publish/action.yml" 2>"$TMP/lib-check.err"; then
  ok "OO: library stub publishes the resolved tag through mcp-publish, npm only, tested, waited, bound to main"
else bad "OO: library stub" "$(cat "$TMP/lib-check.err")"; fi

# A library has no skill to package and no server to deploy beside it: a
# fly_dir on one is a config nothing would honour, so it fails loudly.
if bash "$ROLLOUT" FAKE/libbad --render "$TMP/libbad" >"$TMP/libbad.err" 2>&1; then
  bad "OO: library + fly_dir" "rendered; want a hard error"
elif grep -q 'fly_dir' "$TMP/libbad.err"; then ok "OO: library + fly_dir is a hard error"
else bad "OO: library + fly_dir error" "$(cat "$TMP/libbad.err")"; fi

# --check renders through the same branch.
OUT="$TMP/out.txt"; ERR="$TMP/err.txt"
GH_FIXTURES="$LIB" bash "$ROLLOUT" FAKE/lib --check > "$OUT" 2> "$ERR"; CODE=$?
assert_has  OO "OK       FAKE/lib"
assert_code OO 0
# Captured first, not piped into `grep -q`: grep exits on its first match, the
# writer takes SIGPIPE, and pipefail then fails a body that was correct.
LIB_BODY=$(bash "$ROLLOUT" FAKE/lib --pr-body 2>&1)
if grep -q 'npm library publish' <<<"$LIB_BODY"; then
  ok "OO: the PR body names the library release"
else bad "OO: PR body" "no library line: $LIB_BODY"; fi

# --- PP: `ci: swift` renders the Swift CI stub --------------------------------
# swift-calendar/mail/notes/photos-automation carried four copies of one gated
# SwiftPM CI on the shared self-hosted Mac (two byte-identical, two one-line
# variants). Rendered, with the variants as fleet.json keys: swift_timeout and
# swift_lint_command (empty drops the lint step).
SWC="$TMP/swc";           bash "$ROLLOUT" FAKE/swc       --render "$SWC"    >/dev/null 2>"$TMP/swc.err" \
  || bad "PP: FAKE/swc renders" "$(cat "$TMP/swc.err")"
SWF="$TMP/swcfmt";        bash "$ROLLOUT" FAKE/swcfmt    --render "$SWF"    >/dev/null 2>"$TMP/swcfmt.err" \
  || bad "PP: FAKE/swcfmt renders" "$(cat "$TMP/swcfmt.err")"
SWN="$TMP/swcnolint";     bash "$ROLLOUT" FAKE/swcnolint --render "$SWN"    >/dev/null 2>"$TMP/swcn.err" \
  || bad "PP: FAKE/swcnolint renders" "$(cat "$TMP/swcn.err")"
cat > "$TMP/swc-check.rb" <<'RUBY'
require 'yaml'
errs = []
[[ARGV[0], '10', 'swiftformat Sources Tests --lint'],
 [ARGV[1], '15', 'swiftformat . --lint'],
 [ARGV[2], '15', nil]].each do |path, timeout, lint|
  src = File.read(path)
  tag = File.basename(File.dirname(File.dirname(File.dirname(path))))
  errs << "#{tag}: unrendered placeholder #{src[/__[A-Z_]+__/]}" if src =~ /__[A-Z_]+__/
  wf  = YAML.load(src)
  on  = wf['on'] || wf[true]
  errs << "#{tag}: name is #{wf['name'].inspect}, want CI" unless wf['name'] == 'CI'
  errs << "#{tag}: no labeled pull_request trigger" unless (on.dig('pull_request', 'types') || []).include?('labeled')
  errs << "#{tag}: lost workflow_call (release workflows call ci.yml)" unless on.key?('workflow_call')
  errs << "#{tag}: permissions #{wf['permissions'].inspect}" unless wf['permissions'] == { 'contents' => 'read', 'statuses' => 'write' }
  job = wf.dig('jobs', 'ci') || {}
  errs << "#{tag}: runs-on #{job['runs-on'].inspect}" unless job['runs-on'] == ['self-hosted', 'macOS']
  errs << "#{tag}: no fork guard (forks must never run on the shared Mac)" unless job['if'].to_s.include?('github.event.pull_request.head.repo.full_name == github.repository')
  errs << "#{tag}: timeout #{job['timeout-minutes'].inspect}, want #{timeout}" unless job['timeout-minutes'].to_s == timeout
  steps = job['steps'] || []
  first = steps.first || {}
  errs << "#{tag}: arm-gate is not the first step" unless first['uses'].to_s.include?('/arm-gate@') && first['id'] == 'gate' && first.dig('with', 'mode') == 'status'
  last = steps.last || {}
  errs << "#{tag}: report-ci-gated is not the last step" unless last['uses'].to_s.include?('/report-ci-gated@')
  errs << "#{tag}: report step is not always()" unless last['if'] == 'always()'
  errs << "#{tag}: report step does not pass the gate" unless last.dig('with', 'run') == '${{ steps.gate.outputs.run }}' && last.dig('with', 'gate-outcome') == '${{ steps.gate.outcome }}' && last.dig('with', 'job-status') == '${{ job.status }}'
  steps[1...-1].each { |s| errs << "#{tag}: step #{(s['name'] || s['uses']).inspect} lacks the run guard" unless s['if'] == "steps.gate.outputs.run == 'true'" }
  runs = steps.map { |s| s['run'].to_s }
  errs << "#{tag}: no swift build" unless runs.include?('swift build')
  errs << "#{tag}: no swift test" unless runs.include?('swift test')
  errs << "#{tag}: Xcode not selected via DEVELOPER_DIR" unless runs.any? { |r| r.include?('DEVELOPER_DIR=') }
  lint_steps = steps.select { |s| s['name'].to_s =~ /lint/i }
  if lint
    errs << "#{tag}: lint #{lint_steps.map { |s| s['run'] }.inspect}, want #{lint.inspect}" unless lint_steps.size == 1 && lint_steps[0]['run'] == lint
  else
    errs << "#{tag}: renders a lint step with no lint command" unless lint_steps.empty?
  end
end
abort(errs.join("\n")) unless errs.empty?
RUBY
if ruby "$TMP/swc-check.rb" "$SWC/.github/workflows/ci.yml" "$SWF/.github/workflows/ci.yml" \
     "$SWN/.github/workflows/ci.yml" 2>"$TMP/swc-check.err"; then
  ok "PP: Swift CI is gated, self-hosted, fork-guarded, reports last, and honours timeout/lint"
else bad "PP: Swift CI stub" "$(cat "$TMP/swc-check.err")"; fi
# Fork PRs skip the job on the self-hosted Mac, so nothing would report their
# CI: the workflow_run fork reporter belongs to the hosted node CI only.
[ -e "$SWC/.github/workflows/ci-fork-status.yml" ] \
  && bad "PP: ci-fork-status" "rendered for a swift repo" \
  || ok "PP: a swift repo gets no ci-fork-status.yml"
OUT="$TMP/out.txt"; ERR="$TMP/err.txt"
GH_FIXTURES="$SWC" bash "$ROLLOUT" FAKE/swc --check > "$OUT" 2> "$ERR"; CODE=$?
assert_has  PP "OK       FAKE/swc"
assert_code PP 0

# --- QQ: an unknown ci/release mode is a hard error -------------------------
# Every mode check is an equality test, so a typo (`ci: gradle`, `release:
# npm`) used to render NO ci.yml / release-please.yml at all — and --check
# then reported a repo holding hand-written ones as perfectly in sync.
for spec in FAKE/badci:ci FAKE/badrel:release; do
  r="${spec%%:*}"; k="${spec#*:}"
  if bash "$ROLLOUT" "$r" --render "$TMP/qq-$k" >"$TMP/qq.err" 2>&1; then
    bad "QQ: unknown $k mode" "$r rendered; want a hard error"
  elif grep -q "::error::$r: $k '" "$TMP/qq.err"; then ok "QQ: an unknown $k mode is a hard error"
  else bad "QQ: unknown $k mode error" "$(cat "$TMP/qq.err")"; fi
done

# --- MM: allotmint opts in to gradle-verify -----------------------------------
# allotmint is the repo gradle-verify exists for: every Gradle dependabot PR in
# its history needed the verification metadata regenerated by hand. Its entry
# is pinned against the REAL fleet.json, and rendered from it, so a later edit
# that drops a task (or the iOS-klib property) is a red test, not a quiet
# regen that misses checksums CI then fails on. The list is allotmint's
# CLAUDE.md regen command minus the Mac-only XCFramework task, which cannot run
# on ubuntu; -Pallotmint.iosKlibs declares the iOS targets on Linux instead.
MM_TASKS='-Pallotmint.iosKlibs :shared:build :backend:build :androidApp:build :androidApp:bundleRelease :shared:jsBrowserProductionLibraryDistribution :backend:collectReachabilityMetadata :backend:nativeCompileClasspathJar :backend:dependencies'
for spec in lockfix=gradle-verify java_version=25 "lockfix_gradle_tasks=$MM_TASKS"; do
  k="${spec%%=*}"; want="${spec#*=}"
  got=$(jq -r --arg k "$k" '.repos[] | select(.repo == "nullnet-app/allotmint") | .[$k] // empty' "$HERE/fleet.json")
  if [ "$got" = "$want" ]; then ok "MM: allotmint sets $k"
  else bad "MM: allotmint $k" "fleet.json has '${got:-<missing>}', want '$want'"; fi
done
MM_OUT="$TMP/mm-render"
if bash "$HERE/scripts/rollout.sh" nullnet-app/allotmint --render "$MM_OUT" --only dependabot-lockfix >/dev/null 2>"$TMP/mm.err"; then
  ok "MM: allotmint renders from the real fleet.json"
else bad "MM: allotmint render" "$(cat "$TMP/mm.err")"; fi
cat > "$TMP/mm-check.rb" <<'RUBY'
require 'yaml'
src  = File.read(ARGV[0])
job  = (YAML.safe_load(src)['jobs'] || {})['lockfix'] || {}
w    = job['with'] || {}
errs = []
errs << "unsubstituted placeholder #{src[/__[A-Z_]+__/]}" if src =~ /__[A-Z_]+__/
errs << "java-version is #{w['java-version'].inspect}" unless w['java-version'] == '25'
errs << "release_pat is #{job.dig('secrets', 'release_pat').inspect}" unless job.dig('secrets', 'release_pat') == '${{ secrets.NULLNET_RELEASE_PAT }}'
cmd = w['lockfix-command'].to_s
errs << 'lockfix-command lacks the allotmint task list' unless cmd.include?("--write-verification-metadata sha256 --continue #{ARGV[1]} -x test -x check")
errs << 'lockfix-command runs the Mac-only XCFramework task' if cmd.include?('XCFramework')
abort errs.join("\n") unless errs.empty?
RUBY
if ruby "$TMP/mm-check.rb" "$MM_OUT/.github/workflows/dependabot-lockfix.yml" "$MM_TASKS" 2>"$TMP/mm-check.err"; then
  ok "MM: allotmint's stub regenerates over its Linux task list on temurin 25"
else bad "MM: allotmint stub" "$(cat "$TMP/mm-check.err")"; fi

# --- FX: `lockfix: fpx-setup` ----------------------------------------------
# A repo whose fpx skill ships a verbatim copy of @fetchproxy/cli's
# skill-reference/SETUP.md, and whose tests pin the two equal, goes red on
# every dependabot bump that changes the text (alphaportal-mcp#126). The stub
# re-copies it. Its repos are public, so it must run on `pull_request`: GitHub
# blocks `pull_request_target` there (startup_failure).
FX_OUT="$TMP/fx"
if bash "$ROLLOUT" FAKE/fpx --render "$FX_OUT" --only dependabot-lockfix >/dev/null 2>"$TMP/fx.err"; then
  ok "FX: fpx-setup renders"
else bad "FX: fpx-setup render" "$(cat "$TMP/fx.err")"; fi
cat > "$TMP/fx-check.rb" <<'RUBY'
require 'yaml'
src  = File.read(ARGV[0])
doc  = YAML.safe_load(src, aliases: false)
on   = doc['on'] || doc[true] || {}
job  = (doc['jobs'] || {})['lockfix'] || {}
w    = job['with'] || {}
errs = []
errs << "unsubstituted placeholder #{src[/__[A-Z_]+__/]}" if src =~ /__[A-Z_]+__/
errs << "runs on #{on.keys.inspect}, want only pull_request" unless on.keys == ['pull_request']
errs << "permissions are #{doc['permissions'].inspect}" unless doc['permissions'] == { 'contents' => 'read' }
errs << "uses #{job['uses'].inspect}" unless job['uses'] == 'chrischall/workflows/.github/workflows/reusable-dependabot-lockfix.yml@main'
%w[pull_request.user.login github.actor].each { |k|
  errs << "the job is not gated on #{k}" unless job['if'].to_s.include?("#{k} == 'dependabot[bot]'") }
errs << "release_pat is #{job.dig('secrets', 'release_pat').inspect}" unless job.dig('secrets', 'release_pat') == '${{ secrets.RELEASE_PAT }}'
errs << "node-version is #{w['node-version'].inspect}" if w['node-version'].to_s.empty?
errs << 'the install may run package scripts' unless w['lockfix-command'].to_s.include?('npm ci --ignore-scripts')
errs << 'dependabot would stop rebasing: no [dependabot skip]' unless w['commit-message'].to_s.include?('[dependabot skip]')
abort errs.join("\n") unless errs.empty?
File.write(ARGV[1], w['lockfix-command'])
File.write(ARGV[2], w['commit-paths'])
RUBY
if ruby "$TMP/fx-check.rb" "$FX_OUT/.github/workflows/dependabot-lockfix.yml" "$TMP/fx-cmd.sh" "$TMP/fx-paths" 2>"$TMP/fx-check.err"; then
  ok "FX: the stub runs on pull_request, dependabot only, with scripts off"
else bad "FX: stub shape" "$(cat "$TMP/fx-check.err")"; fi

# The command, run as the reusable's `run:` step runs it, against a fake npm
# that "installs" a CLI carrying a newer reference.
mkdir -p "$TMP/fx-bin"
cat > "$TMP/fx-bin/npm" <<'NPM'
#!/usr/bin/env bash
[ "$*" = "ci --ignore-scripts" ] || exit 99
[ "${FX_NO_CLI:-}" = 1 ] && exit 0
mkdir -p node_modules/@fetchproxy/cli/skill-reference
printf '# fpx setup (shared reference)\n\nnew text\n' > node_modules/@fetchproxy/cli/skill-reference/SETUP.md
NPM
chmod +x "$TMP/fx-bin/npm"
fx_repo() { # fx_repo <case>: a git repo with an unrelated SETUP.md in it
  FX_DIR="$TMP/fx-run-$1"; rm -rf "$FX_DIR"; mkdir -p "$FX_DIR/skills/other/references"
  echo node_modules > "$FX_DIR/.gitignore"
  printf '# Something else\n' > "$FX_DIR/skills/other/references/SETUP.md"
}
fx_copy() { mkdir -p "$FX_DIR/$(dirname "$1")"; printf '# fpx setup (shared reference)\n\nold text\n' > "$FX_DIR/$1"; }
fx_run() {
  git -C "$FX_DIR" init -q; git -C "$FX_DIR" add -A
  git -C "$FX_DIR" -c user.name=t -c user.email=t@t commit -qm init
  FX_LOG=$(cd "$FX_DIR" && PATH="$TMP/fx-bin:$PATH" bash --noprofile --norc -eo pipefail "$TMP/fx-cmd.sh" 2>&1); FX_CODE=$?
  # What the packaging step sees: drift within commit-paths, per pathspec.
  local p; local -a specs; read -ra specs < "$TMP/fx-paths" || true
  FX_SEEN=$(for p in ${specs[@]+"${specs[@]}"}; do git -C "$FX_DIR" status --porcelain -- "$p"; done | sort -u)
}
for f in skills/a-fpx/references/fpx-setup.md skills/a-fpx/references/SETUP.md; do
  fx_repo "${f##*/}"; fx_copy "$f"; fx_run
  if [ "$FX_CODE" = 0 ] && [ "$FX_SEEN" = " M $f" ] \
     && cmp -s "$FX_DIR/$f" "$FX_DIR/node_modules/@fetchproxy/cli/skill-reference/SETUP.md"; then
    ok "FX: refreshes ${f##*/} within commit-paths and leaves an unrelated SETUP.md alone"
  else bad "FX: refresh ${f##*/}" "exit $FX_CODE, drift '$FX_SEEN': $FX_LOG"; fi
done
fx_repo nocopy; fx_run
if [ "$FX_CODE" != 0 ] && grep -q '::error::' <<<"$FX_LOG"; then ok "FX: a repo with no copy to refresh fails loudly"
else bad "FX: no copy" "exit $FX_CODE: $FX_LOG"; fi
fx_repo nocli; fx_copy skills/a-fpx/references/fpx-setup.md
FX_NO_CLI=1 fx_run
if [ "$FX_CODE" != 0 ] && [ -z "$FX_SEEN" ]; then ok "FX: a missing upstream reference fails without touching the copy"
else bad "FX: no upstream" "exit $FX_CODE, drift '$FX_SEEN'"; fi

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
