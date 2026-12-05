#!/usr/bin/env bash
# Unit tests for .github/actions/mcp-publish/action.yml's `Build .mcpb bundle`
# step — specifically what goes INTO the bundle.
#
# Extracted from the shipped YAML at run time (same technique as
# skill-resolve.test.sh / mcp-registry-publish.test.sh), with `npx` stubbed so
# the "pack" just records the directory it ran in and every file it would see.
#
# Why this exists: 77 fleet repos carried a `.mcpbignore` — 35 variants of a
# denylist whose own header says "ship just three files: manifest.json,
# dist/bundle.js, package.json". A denylist ships whatever nobody thought to
# list (a new docs/ dir, a local .env, a stray coverage/), and the 35 variants
# had drifted on exactly that. The step now stages an ALLOWLIST into a temp dir
# and packs that, unless the package still has its own .mcpbignore — then it
# packs in place exactly as before, so nothing changes for a repo until it
# deletes the file.
#
# Usage: bash scripts/mcpb-stage.test.sh
set -uo pipefail   # no -e: assertions need to observe failures

HERE="$(cd "$(dirname "$0")/.." && pwd)"
ACTION="$HERE/.github/actions/mcp-publish/action.yml"
# Not cleaned up on exit: fleet rule — no `rm -rf` on a variable path. Each
# case gets its own fresh directory under this one instead of reusing it.
TMP="$(mktemp -d)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }

STEP_NAME="Build .mcpb bundle"
ruby -ryaml -e '
  a = YAML.load_file(ARGV[0])
  step = (a["runs"]["steps"] || []).find { |s| s["name"] == ARGV[2] }
  abort("could not find `#{ARGV[2]}` step") unless step
  File.write(ARGV[1], step["run"])
  File.write(ARGV[1] + ".env", (step["env"] || {}).keys.join(" "))
' "$ACTION" "$TMP/build.sh" "$STEP_NAME" \
  || { echo "FAIL: could not extract step from $ACTION"; exit 1; }

# The step must read the extras input through env, never by interpolating
# ${{ inputs.* }} into the script (a value would be parsed as shell).
if grep -q 'MCPB_INCLUDE' "$TMP/build.sh.env"; then
  ok "the extras input reaches the step through env (MCPB_INCLUDE)"
else
  bad "the extras input reaches the step through env (MCPB_INCLUDE)" "env keys: $(cat "$TMP/build.sh.env")"
fi
if grep -q '\${{' "$TMP/build.sh"; then
  bad "no \${{ }} interpolation inside the run script" "$(grep -n '\${{' "$TMP/build.sh")"
else
  ok "no \${{ }} interpolation inside the run script"
fi

# npx stub: `npx @anthropic-ai/mcpb@X pack` records cwd + its file list, then
# writes <manifest name>.mcpb into cwd like the real pack. PACK_FAIL=1 fails.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/npx" <<'STUB'
#!/usr/bin/env bash
case "$*" in *mcpb@*" pack"*) ;; *) echo "unexpected npx: $*" >&2; exit 97 ;; esac
[ "${PACK_FAIL:-0}" = 1 ] && { echo "ERROR: Manifest validation failed" >&2; exit 1; }
n=$(cat "$PACK_LOG.count" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$PACK_LOG.count"
pwd -P > "$PACK_LOG.$n.cwd"
find . -type f | sed 's#^\./##' | LC_ALL=C sort > "$PACK_LOG.$n.files"
name=$(node -p 'require("./manifest.json").name')
echo bundle > "./$name.mcpb"
STUB
chmod +x "$TMP/bin/npx"
export PATH="$TMP/bin:$PATH"

CASE=0
# new_repo: fresh fixture root; sets R. A typical bundled MCP package at ".".
new_repo() {
  CASE=$((CASE+1)); R="$TMP/case$CASE"; mkdir -p "$R/runner"
  : > "$R/dirs.txt"
}
# add_pkg <dir> [entry]: a package with a manifest, build output and the usual
# clutter a denylist has to remember to exclude.
add_pkg() {
  local d="$R/$1" entry="${2:-dist/bundle.js}" name
  name="$(basename "$1")"; [ "$1" = . ] && name=ofw-mcp
  mkdir -p "$d/dist" "$d/src" "$d/node_modules/dep" "$d/docs" "$d/coverage"
  printf '{"name":"%s","version":"1.2.3","server":{"type":"node","entry_point":"%s"}}\n' \
    "$name" "$entry" > "$d/manifest.json"
  printf '{"name":"%s","type":"module"}\n' "$name" > "$d/package.json"
  mkdir -p "$d/$(dirname "$entry")"; echo 'console.log(1)' > "$d/$entry"
  echo 'x' > "$d/dist/other.js"; echo 'x' > "$d/dist/bundle.js.map"
  echo 'x' > "$d/src/index.ts"; echo 'x' > "$d/node_modules/dep/index.js"
  echo 'x' > "$d/docs/notes.md"; echo 'x' > "$d/coverage/lcov.info"
  echo 'SECRET=1' > "$d/.env"; echo 'x' > "$d/README.md"; echo 'MIT' > "$d/LICENSE"
  echo "$1" >> "$R/dirs.txt"
}
# set_manifest <dir> <jq filter>
set_manifest() { local f="$R/$1/manifest.json"; jq "$2" "$f" > "$f.new" && mv "$f.new" "$f"; }

run_step() { # sets STEP_RC, OUT, PACKS (number of packs)
  export PACK_LOG="$R/pack"
  ( cd "$R" \
    && GITHUB_WORKSPACE="$R" GITHUB_ACTION_PATH="$HERE/.github/actions/mcp-publish" RUNNER_TEMP="$R/runner" PUBLISH_DIRS_FILE="$R/dirs.txt" \
       MCP_PUBLISH_NAME="${NAME:-ofw-mcp}" VERSION=1.2.3 MCPB_INCLUDE="${MCPB_INCLUDE:-}" \
       PACK_FAIL="${PACK_FAIL:-0}" \
       bash -eo pipefail "$TMP/build.sh" ) > "$R/out" 2>&1
  STEP_RC=$?
  OUT="$(cat "$R/out")"
  PACKS="$(cat "$R/pack.count" 2>/dev/null || echo 0)"
}
files_of() { cat "$R/pack.$1.files" 2>/dev/null; }
cwd_of()   { cat "$R/pack.$1.cwd" 2>/dev/null; }
reset() { unset MCPB_INCLUDE NAME PACK_FAIL; }

# --- 1. no .mcpbignore: allowlist staged, packed outside the source tree ------
reset; new_repo; add_pkg .; run_step
want=$'LICENSE\ndist/bundle.js\nmanifest.json\npackage.json'
[ "$STEP_RC" -eq 0 ] && ok "no .mcpbignore: step succeeds" || bad "no .mcpbignore: step succeeds" "rc=$STEP_RC $OUT"
[ "$(files_of 1)" = "$want" ] \
  && ok "no .mcpbignore: bundle holds exactly manifest.json, the entry point, package.json, LICENSE" \
  || bad "no .mcpbignore: bundle holds exactly the allowlist" "got: $(files_of 1 | tr '\n' ' ')"
case "$(cwd_of 1)" in
  "$(cd "$R" && pwd -P)"|"") bad "no .mcpbignore: packs a staging dir, not the package dir" "cwd=$(cwd_of 1)" ;;
  *) ok "no .mcpbignore: packs a staging dir, not the package dir" ;;
esac
[ -f "$R/ofw-mcp-1.2.3.mcpb" ] \
  && ok "no .mcpbignore: asset lands at the workspace root as <name>-<version>.mcpb" \
  || bad "no .mcpbignore: asset lands at the workspace root" "$(ls "$R")"
grep -q 'staged' <<<"$OUT" \
  && ok "no .mcpbignore: the log lists what was staged" \
  || bad "no .mcpbignore: the log lists what was staged" "$OUT"

# --- 2. LICENSE is optional --------------------------------------------------
reset; new_repo; add_pkg .; mv "$R/LICENSE" "$R/LICENSE.bak"; run_step
[ "$STEP_RC" -eq 0 ] && [ "$(files_of 1)" = $'dist/bundle.js\nmanifest.json\npackage.json' ] \
  && ok "no LICENSE: the three-file allowlist still packs" \
  || bad "no LICENSE: the three-file allowlist still packs" "rc=$STEP_RC files: $(files_of 1 | tr '\n' ' ') $OUT"

# --- 3. back-compat: a package with .mcpbignore packs in place ----------------
reset; new_repo; add_pkg .; printf 'src/\nnode_modules/\n' > "$R/.mcpbignore"; run_step
[ "$STEP_RC" -eq 0 ] && [ "$(cwd_of 1)" = "$(cd "$R" && pwd -P)" ] \
  && ok ".mcpbignore present: packs in the package dir, unchanged behaviour" \
  || bad ".mcpbignore present: packs in the package dir" "rc=$STEP_RC cwd=$(cwd_of 1) $OUT"
grep -q -e '^docs/notes.md$' "$R/pack.1.files" \
  && ok ".mcpbignore present: the allowlist is NOT applied on top of it" \
  || bad ".mcpbignore present: the allowlist is NOT applied on top of it" "$(files_of 1 | tr '\n' ' ')"
[ -f "$R/ofw-mcp-1.2.3.mcpb" ] \
  && ok ".mcpbignore present: asset name unchanged" || bad ".mcpbignore present: asset name unchanged" "$(ls "$R")"

# --- 4. the entry point comes from the manifest, not a hardcoded path ---------
reset; new_repo; NAME=gogcli-mcp
echo '{"private":true}' > "$R/package.json"
add_pkg packages/gogcli-mcp-gmail dist/index.js
add_pkg packages/gogcli-mcp-docs dist/index.js
printf 'src/\n' > "$R/packages/gogcli-mcp-docs/.mcpbignore"
run_step
[ "$STEP_RC" -eq 0 ] && [ "$PACKS" = 2 ] \
  && ok "monorepo: one pack per package, mixed staged/in-place" \
  || bad "monorepo: one pack per package" "rc=$STEP_RC packs=$PACKS $OUT"
grep -q -e '^dist/index.js$' "$R/pack.1.files" && ! grep -q -e 'bundle' "$R/pack.1.files" \
  && ok "monorepo: a dist/index.js entry point is staged (gogcli layout)" \
  || bad "monorepo: a dist/index.js entry point is staged" "$(files_of 1 | tr '\n' ' ')"
[ -f "$R/gogcli-mcp-gmail-1.2.3.mcpb" ] && [ -f "$R/gogcli-mcp-docs-1.2.3.mcpb" ] \
  && ok "monorepo: per-package asset names unchanged" || bad "monorepo: per-package asset names" "$(ls "$R")"

# --- 5. icons and screenshots the manifest names are staged -------------------
reset; new_repo; add_pkg .
mkdir -p "$R/assets/shots"; echo png > "$R/icon.png"; echo png > "$R/assets/icon-dark.png"
echo png > "$R/assets/shots/one.png"
set_manifest . '.icon="icon.png" | .icons=[{"src":"assets/icon-dark.png","size":"32x32"}] | .screenshots=["assets/shots/one.png"]'
run_step
for f in icon.png assets/icon-dark.png assets/shots/one.png; do
  grep -qx -e "$f" "$R/pack.1.files" && ok "manifest-referenced asset staged: $f" \
    || bad "manifest-referenced asset staged: $f" "$(files_of 1 | tr '\n' ' ') $OUT"
done

# --- 6. extras declared through the input (files and whole directories) -------
reset; new_repo; add_pkg .; mkdir -p "$R/assets/sub"; echo a > "$R/assets/a.txt"; echo b > "$R/assets/sub/b.txt"
MCPB_INCLUDE=$'assets\n  README.md  \n\n'; run_step
[ "$STEP_RC" -eq 0 ] && grep -qx -e 'assets/a.txt' "$R/pack.1.files" && grep -qx -e 'assets/sub/b.txt' "$R/pack.1.files" \
  && grep -qx -e 'README.md' "$R/pack.1.files" \
  && ok "mcpb-include input: files and directories are staged (blank lines, padding ignored)" \
  || bad "mcpb-include input: files and directories are staged" "rc=$STEP_RC $(files_of 1 | tr '\n' ' ') $OUT"
grep -q -e '^docs/' "$R/pack.1.files" && bad "mcpb-include input: nothing undeclared rides along" "$(files_of 1 | tr '\n' ' ')" \
  || ok "mcpb-include input: nothing undeclared rides along"

# --- 7. extras declared in the manifest's _meta -------------------------------
reset; new_repo; add_pkg .; mkdir -p "$R/bin"; echo sh > "$R/bin/helper.sh"
set_manifest . '._meta={"io.github.chrischall/mcp-publish":{"mcpb_include":["bin/helper.sh"]}}'
run_step
[ "$STEP_RC" -eq 0 ] && grep -qx -e 'bin/helper.sh' "$R/pack.1.files" \
  && ok "manifest _meta mcpb_include: extras are staged" \
  || bad "manifest _meta mcpb_include: extras are staged" "rc=$STEP_RC $(files_of 1 | tr '\n' ' ') $OUT"

# --- 8. failures must be loud, never a silently thinner bundle ----------------
reset; new_repo; add_pkg .; MCPB_INCLUDE="nope.txt"; run_step
[ "$STEP_RC" -ne 0 ] && grep -q '::error' <<<"$OUT" && grep -q 'nope.txt' <<<"$OUT" \
  && ok "a declared extra that does not exist fails the step, naming it" \
  || bad "a declared extra that does not exist fails the step" "rc=$STEP_RC $OUT"

for p in ../outside.txt /etc/passwd 'assets/../../x'; do
  reset; new_repo; add_pkg .; echo x > "$R/outside.txt"; MCPB_INCLUDE="$p"; run_step
  [ "$STEP_RC" -ne 0 ] && grep -q '::error' <<<"$OUT" \
    && ok "an extra escaping the package dir is refused: $p" \
    || bad "an extra escaping the package dir is refused: $p" "rc=$STEP_RC $OUT"
done

reset; new_repo; add_pkg .; rm "$R/dist/bundle.js"; run_step
[ "$STEP_RC" -ne 0 ] && grep -q '::error' <<<"$OUT" && grep -q 'dist/bundle.js' <<<"$OUT" \
  && ok "a missing entry point fails the step, naming it" \
  || bad "a missing entry point fails the step" "rc=$STEP_RC $OUT"

reset; new_repo; add_pkg .; set_manifest . 'del(.server.entry_point)'; run_step
[ "$STEP_RC" -ne 0 ] && grep -q '::error' <<<"$OUT" \
  && ok "a manifest with no server.entry_point fails rather than packing a bundle with no server" \
  || bad "a manifest with no server.entry_point fails" "rc=$STEP_RC $OUT"

reset; new_repo; add_pkg .; PACK_FAIL=1; run_step
[ "$STEP_RC" -ne 0 ] && grep -q 'mcpb pack failed' <<<"$OUT" \
  && ok "a failing pack of a staged dir still fails the step" \
  || bad "a failing pack of a staged dir still fails the step" "rc=$STEP_RC $OUT"

# --- 9. the source tree is left alone ----------------------------------------
reset; new_repo; add_pkg .; run_step
stray=$(find "$R" -maxdepth 1 -name '*.mcpb' ! -name 'ofw-mcp-1.2.3.mcpb')
[ -z "$stray" ] && ok "no stray .mcpb left in the package dir" \
  || bad "no stray .mcpb left in the package dir" "$stray"
[ -f "$R/src/index.ts" ] && [ -f "$R/.env" ] && [ ! -e "$R/.mcpbignore" ] \
  && ok "staging leaves the checkout untouched" || bad "staging leaves the checkout untouched" "$(ls -a "$R")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
