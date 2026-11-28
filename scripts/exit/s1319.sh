#!/bin/bash
# s1319: the swift suite has an Xcode health check (decision 1309).
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "s1319: $*" >&2; exit 1; }

grep -q '^env = "xcode"$' .mason/mason.toml || fail "the swift suite has no xcode environment"
grep -q '^health = .*bash scripts/xcode-health.sh' .mason/mason.toml || fail "no health check"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
dev="$tmp/Contents/Developer"
res="$tmp/Contents/SharedFrameworks/DVTInstrumentsFoundation.framework/Versions/A/Resources"
mkdir -p "$dev" "$res"

check() { DEVELOPER_DIR="$dev" bash scripts/xcode-health.sh 2>&1; }

out="$(check)" && fail "passed with no DTServiceHub"
[[ "$out" == *"no DTServiceHub"* ]] || fail "unexpected reason: $out"

echo 'not signed' > "$res/DTServiceHub"
out="$(check)" && fail "passed with an unsigned DTServiceHub"
[[ "$out" == *"signature rejected"* && "$out" != *$'\n'* ]] || fail "unexpected reason: $out"

cp /usr/bin/true "$res/DTServiceHub"
/usr/bin/codesign --force --sign - "$res/DTServiceHub" 2>/dev/null
check || fail "rejected a validly signed DTServiceHub"
echo "s1319: ok"
