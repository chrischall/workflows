#!/usr/bin/env bash
# Guard: no composite action carries a literal expression (dollar-brace-brace) in its
# header — `name:` and `description:`, everything before the first top-level `inputs:`,
# `outputs:` or `runs:`. GitHub evaluates expressions there when it LOADS the action,
# where `steps`, `secrets` and most contexts do not exist, so the load fails
# ("Unrecognized named-value: 'steps'") and every caller's job fails before its first
# step. #404 shipped three such usage examples; report-ci-gated broke CI fleet-wide.
set -uo pipefail   # no -e: assertions need to observe failures
cd "$(dirname "$0")/.."

pass=0; fail=0
ok()  { echo "ok   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; printf '%s\n' "$2" | sed 's/^/     /'; fail=$((fail+1)); }

# The header of an action.yml: lines before the first top-level inputs/outputs/runs key.
header_exprs() { awk '/^(inputs|outputs|runs):/{exit} index($0, "${{") {print FILENAME":"FNR": "$0}' "$1"; }

# The scan must catch the shape #404 shipped, or a green run means nothing.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
printf '%s\n' 'name: x' 'description: >' '  usage:' '        run: ${{ steps.gate.outputs.run }}' 'runs:' '  using: composite' > "$tmp/bad.yml"
printf '%s\n' 'name: x' 'description: plain' 'outputs:' '  y:' '    value: ${{ steps.a.outputs.y }}' 'runs:' '  using: composite' > "$tmp/good.yml"
if [ -n "$(header_exprs "$tmp/bad.yml")" ]; then ok "scan catches an expression in a description"; else bad "scan misses an expression in a description" "$tmp/bad.yml"; fi
if [ -z "$(header_exprs "$tmp/good.yml")" ]; then ok "scan allows an expression in an output value"; else bad "scan flags an output value" "$tmp/good.yml"; fi

for f in .github/actions/*/action.yml; do
  hits=$(header_exprs "$f")
  if [ -z "$hits" ]; then ok "$f"; else bad "$f has an expression in its name or description" "$hits"; fi
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
