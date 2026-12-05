#!/usr/bin/env bash
# Stage the files an .mcpb bundle ships into an empty directory, so `mcpb pack`
# can run there instead of in the package's source tree.
#
# Usage: stage-mcpb.sh <package-dir> <stage-dir>
#   env MCPB_INCLUDE  optional extras, one path per line, relative to
#                     <package-dir>; a directory brings its whole tree.
#
# The allowlist:
#   manifest.json, package.json        (package.json carries "type": "module")
#   manifest.server.entry_point        (dist/bundle.js for the bundled fleet)
#   LICENSE, LICENSE.md, LICENSE.txt   (if present)
#   manifest.icon, icons[].src, screenshots[]  (whatever the manifest names)
#   manifest._meta["io.github.chrischall/mcp-publish"].mcpb_include[]
#   $MCPB_INCLUDE
#
# This replaces the per-repo .mcpbignore denylists (77 of them, 35 variants):
# a denylist ships whatever nobody remembered to list. Anything the manifest
# or the caller names that is missing, or that resolves outside the package
# dir, is an error — never a silently thinner bundle.
set -euo pipefail

PKG="${1:?usage: stage-mcpb.sh <package-dir> <stage-dir>}"
STAGE="${2:?usage: stage-mcpb.sh <package-dir> <stage-dir>}"
PKG_REAL="$(cd "$PKG" && pwd -P)"
mkdir -p "$STAGE"

err() { echo "::error title=mcpb staging failed::$PKG — $*"; exit 1; }

[ -f "$PKG_REAL/manifest.json" ] || err "no manifest.json"
[ -f "$PKG_REAL/package.json" ] || err "no package.json"

# Everything the manifest names, one path per line. A manifest with no
# server.entry_point would pack a bundle with no server in it.
if ! DECLARED="$(cd "$PKG_REAL" && node -e '
  const m = JSON.parse(require("fs").readFileSync("manifest.json", "utf8"));
  const out = [];
  const ep = m.server && m.server.entry_point;
  if (typeof ep !== "string" || ep === "") {
    console.error("manifest.json has no server.entry_point"); process.exit(3);
  }
  out.push(ep);
  if (typeof m.icon === "string") out.push(m.icon);
  for (const i of Array.isArray(m.icons) ? m.icons : []) if (i && typeof i.src === "string") out.push(i.src);
  for (const s of Array.isArray(m.screenshots) ? m.screenshots : []) if (typeof s === "string") out.push(s);
  const meta = (m._meta || {})["io.github.chrischall/mcp-publish"] || {};
  for (const x of Array.isArray(meta.mcpb_include) ? meta.mcpb_include : []) if (typeof x === "string") out.push(x);
  console.log(out.join("\n"));
' 2>&1)"; then
  err "$DECLARED"
fi

# A relative path that stays inside the package dir, or an error.
check_path() {
  local p="$1"
  case "$p" in
    /*) err "'$p' is absolute; extras are paths relative to the package dir" ;;
    ..|../*|*/..|*/../*) err "'$p' leaves the package dir" ;;
  esac
  [ -e "$PKG_REAL/$p" ] || err "'$p' is declared for the bundle but does not exist (was the build run?)"
  local real
  real="$(cd "$PKG_REAL" && realpath -- "$p")"
  case "$real" in
    "$PKG_REAL"/*) ;;
    *) err "'$p' resolves outside the package dir ($real)" ;;
  esac
}

stage() {
  local p="$1"
  p="${p#./}"
  check_path "$p"
  mkdir -p "$STAGE/$(dirname "$p")"
  cp -R -- "$PKG_REAL/$p" "$STAGE/$(dirname "$p")/"
}

stage manifest.json
stage package.json
for lic in LICENSE LICENSE.md LICENSE.txt; do
  if [ -f "$PKG_REAL/$lic" ]; then stage "$lic"; fi
done
while IFS= read -r p; do
  if [ -n "$p" ]; then stage "$p"; fi
done <<<"$DECLARED"
# Caller extras: trim surrounding whitespace, skip blank lines.
while IFS= read -r p; do
  p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"
  if [ -n "$p" ]; then stage "$p"; fi
done <<<"${MCPB_INCLUDE:-}"

echo "Allowlist staged for $PKG (no .mcpbignore):"
(cd "$STAGE" && find . -type f | sed 's#^\./#  #' | LC_ALL=C sort)
